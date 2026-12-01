require "uri"
require "html"
require "./types"
require "./fetch"
require "./interfaces"
require "./parse" # HTML_TAG_PATTERN を再利用する (Go版では search.go 側の定義を parse.go/export.go が再利用する配置だったが、機能的には同じ)

module X5ch
  module FivechBrowser
    class SearchError < Exception
    end

    # 検索バックエンドは2つある。
    #   - find: 公式 find.5ch.io のスレタイ検索。拾う範囲が広いが並びは勢い順で緩い。
    #   - ff5ch: ff5ch.syoboi.jp のスレタイ検索。題名一致の精度は高いが件数は少ない。
    #
    # 既定の backend="auto" は find を主、ff5ch を副とし、find がエラーになるか
    # 0件だった場合に ff5ch へ自動で切り替える。
    # どちらも結果HTMLから read.cgi リンクを抜く方式で、得られる情報は同等。
    # (Go版 search.go / Python版 search.py と同一仕様)

    SEARCH_BASE_URL      = "https://ff5ch.syoboi.jp/?q="
    FIND_SEARCH_BASE_URL = "https://find.5ch.io/search?q="

    SEARCH_RESULT_PATTERN = /<a\s+[^>]*href="(https?:\/\/[^.]+\.5ch\.(?:net|io)\/test\/read\.cgi\/[^\/]+\/\d+\/?)"[^>]*>(.+?)<\/a>/i
    # find.5ch.io の結果は <a class="list_line_link" href="//host/test/read.cgi/...">
    # の中に <div class="list_line_link_title">題名 (件数)</div> が入る形。
    # Go版の (?is) のうち s (DOTALL) は Crystal では /m が対応する。
    FIND_RESULT_PATTERN     = /<a\s+class="list_line_link"\s+href="(\/\/[^.]+\.5ch\.(?:net|io)\/test\/read\.cgi\/[^\/]+\/\d+\/?)"[^>]*>\s*<div class="list_line_link_title">(.*?)<\/div>/im
    THREAD_URL_PATTERN      = /https?:\/\/([^.]+)\.5ch\.(?:net|io)\/test\/read\.cgi\/([^\/]+)\/(\d+)\/?/
    FIND_THREAD_URL_PATTERN = /^(?:https?:)?\/\/([^.]+)\.5ch\.(?:net|io)\/test\/read\.cgi\/([^\/]+)\/(\d+)\/?/
    TITLE_COUNT_PATTERN     = /^(.*)\((\d+)\)$/
    # find は題名の末尾に [数字] の注記を付けることがある (例: "...購入www [862423712] (508)")。
    FIND_TITLE_NOTE_PATTERN = /\s*\[\d+\]$/

    # ff5ch.syoboi.jp と find.5ch.io は5ch.io自体と異なりUTF-8で応答するため、
    # CP932デコード(decode_to_utf8)ではなくUTF-8としての妥当性チェックのみ行う。
    # 不正なバイト列が混ざっていた場合は置換文字(U+FFFD)に差し替えて処理を続行する
    # (Go版の strings.ToValidUTF8、Ruby原典の String#scrub と同じ役割)。
    def self.to_valid_utf8(body : Bytes) : String
      s = String.new(body)
      s.valid_encoding? ? s : s.scrub
    end

    # clean_title は結果HTMLから抜いた生の題名を整形し、{題名, レス数} を返す。
    # unescape / strip_note は find バックエンドの結果に対してのみ有効にする。
    def self.clean_title(raw_title : String, unescape : Bool, strip_note : Bool) : Tuple(String, Int32)
      title = raw_title.gsub(HTML_TAG_PATTERN, "").strip
      title = HTML.unescape(title) if unescape
      count = 0
      if cm = TITLE_COUNT_PATTERN.match(title)
        title = cm[1].strip
        count = cm[2].to_i? || 0
      end
      title = title.gsub(FIND_TITLE_NOTE_PATTERN, "").strip if strip_note
      {title, count}
    end

    def self.collect_results(matches : Array(Regex::MatchData), thread_pattern : Regex, history : HistoryStore, unescape : Bool, strip_note : Bool) : Array(ThreadInfo)
      results = [] of ThreadInfo

      matches.each do |m|
        full_url = m[1]
        raw_title = m[2]

        url_parts = thread_pattern.match(full_url)
        next unless url_parts

        server = url_parts[1]
        board_name = url_parts[2]
        dat_num = url_parts[3]

        title, count = clean_title(raw_title, unescape, strip_note)

        board_url = "https://#{server}.5ch.io/#{board_name}/"
        dat_file = "#{dat_num}.dat"
        last_read = history.get_last_read(board_url, dat_file)

        results << ThreadInfo.new(
          dat_file: dat_file,
          title: title,
          count: count,
          ikioi: 0.0,
          board_url: board_url,
          last_read: last_read,
          url: "https://#{server}.5ch.io/test/read.cgi/#{board_name}/#{dat_num}/",
        )
      end

      results
    end

    # parse_search_results は検索結果HTMLを ThreadInfo の列に変換する。
    # backend は "find" か "ff5ch" のどちらか。
    def self.parse_search_results(html : String, backend : String, history : HistoryStore) : Array(ThreadInfo)
      if backend == "find"
        collect_results(html.scan(FIND_RESULT_PATTERN), FIND_THREAD_URL_PATTERN, history, true, true)
      else
        collect_results(html.scan(SEARCH_RESULT_PATTERN), THREAD_URL_PATTERN, history, false, false)
      end
    end

    def self.search_with_backend(fetcher : Fetcher, history : HistoryStore, keyword : String, backend : String) : Array(ThreadInfo)
      search_url =
        case backend
        when "ff5ch"
          SEARCH_BASE_URL + URI.encode_www_form(keyword)
        when "find"
          FIND_SEARCH_BASE_URL + URI.encode_www_form(keyword)
        else
          raise SearchError.new("未知の検索バックエンド: #{backend}")
        end

      body, _ =
        begin
          fetcher.fetch(search_url)
        rescue ex : FetchError
          raise SearchError.new("検索エラー: #{ex.message}")
        end

      parse_search_results(to_valid_utf8(body), backend, history)
    end

    # キーワードで既定バックエンド("auto")の全板横断検索を行う。
    # 対話メニューとCLIで同じ検索経路を使う
    # (Rust版・Python版は facade の既定が auto で、TUIからも auto で検索する)。
    def self.search_global(fetcher : Fetcher, history : HistoryStore, keyword : String) : Array(ThreadInfo)
      search_global(fetcher, history, keyword, "auto")
    end

    # backend ("auto" / "find" / "ff5ch") を指定して全板横断検索を行う。
    # "auto" は find を主にし、エラーになるか0件だった場合に ff5ch へ切り替える。
    def self.search_global(fetcher : Fetcher, history : HistoryStore, keyword : String, backend : String) : Array(ThreadInfo)
      return search_with_backend(fetcher, history, keyword, backend) unless backend == "auto"

      results =
        begin
          search_with_backend(fetcher, history, keyword, "find")
        rescue SearchError
          [] of ThreadInfo
        end
      return results unless results.empty?

      search_with_backend(fetcher, history, keyword, "ff5ch")
    end

    # sort_results は検索結果を並べ替える。
    #   - "asis": バックエンドが返した順のまま (find なら勢い順)。
    #   - "new": スレ立て時刻の新しい順。dat番号 (UNIX時刻) の降順で代用する。
    #   - "count": レス数の多い順。
    # 同点の場合は元の順序を保つ (Python の sorted / Go の SliceStable と同じ安定ソート)。
    def self.sort_results(results : Array(ThreadInfo), mode : String) : Array(ThreadInfo)
      case mode
      when "asis"
        results
      when "new"
        indexed = results.each_with_index.to_a
        indexed.sort_by! do |pair|
          r, i = pair
          {-dat_number(r.dat_file), i}
        end
        indexed.map { |pair| pair[0] }
      when "count"
        indexed = results.each_with_index.to_a
        indexed.sort_by! do |pair|
          r, i = pair
          {-r.count, i}
        end
        indexed.map { |pair| pair[0] }
      else
        raise SearchError.new("未知のソート方式: #{mode}")
      end
    end

    def self.dat_number(dat_file : String) : Int32
      dat_file.sub(/\.dat$/, "").to_i? || 0
    end
  end
end

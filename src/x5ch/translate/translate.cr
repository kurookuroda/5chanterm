require "http/client"
require "json"
require "uri"
require "file_utils"

module X5ch
  # Translate は日本語テキストを指定言語へ翻訳する (HN版 hn_rs/hn_py の翻訳機能と同一仕様)。
  #
  # - エンジンは Google Translate の gtx 端点 (キー不要、原文言語は ja 固定)。
  # - 1件ずつ順に処理し、リクエスト間隔 (既定1秒) を空ける。
  # - 失敗は原因で扱いを変える:
  #   * レート制限 (HTTP 429): 以降は確実に失敗するので全体を打ち切る
  #     (RateLimitedError を投げ、呼び出し側は成功分だけで結果を出す)。
  #   * 文が原因の失敗 (400系、応答の異常・訳文が空): 同じ文では再試行しても
  #     無駄なので、その件だけ即失敗にして次へ進む (訳文は空文字)。
  #   * 通信の一過性の失敗 (例外、5xx): 最大5回まで待ち時間を倍々にしながら
  #     再試行し、最終失敗でも呼び出し側は止めず、訳文は空文字を返す。
  # - 長文は「URLエンコード後の長さ3000以下」に分割して送る。
  # - URL と >>アンカー は番兵 (U+E000+番号+U+E001) で保護し、番兵が消えた
  #   断片は原文のまま返す。中国語への翻訳では閉じ側の U+E001 が U+E000 に
  #   化けて返ることがあるため、復元の判定は閉じ側がどちらの文字でもよい。
  # - AA (アスキーアート) の行は翻訳せず原文のまま残す (5ch固有の事情)。
  # - 翻訳結果は ~/.cache/x5ch/translate_<言語>.jsonl に永続化し、再実行時は
  #   キャッシュから即返す。
  # - 並行処理は任意 (jobs、最大2)。既定は1件ずつの直列で、並行時も結果は
  #   入力順に組み直す。レート制限に当たったら新規の着手は止める。
  module Translate
    ENCODED_LIMIT = 3000
    MAX_RETRIES   = 5
    # 同時に送るリクエストの上限。増やしすぎるとレート制限を招くため2に固定。
    MAX_JOBS = 2

    GTX_ENDPOINT = "https://translate.googleapis.com/translate_a/single"

    URL_PATTERN    = /https?:\/\/[^\s<>"'、。！？）」』]+/
    ANCHOR_PATTERN = />>\d+/

    # RateLimitedError は gtx のレート制限 (HTTP 429)。以降のリクエストも
    # 確実に失敗するため、翻訳全体の打ち切りを伝える。
    class RateLimitedError < Exception
    end

    # ContentError は文が原因の失敗 (HTTP 400系)。その件だけの失敗として扱う。
    class ContentError < Exception
    end

    # AA判定に使う文字の範囲 (罫線・ブロック・幾何学・ブラーユ・半角カナ等)。
    private def self.aa_char?(c : Char) : Bool
      o = c.ord
      (0x2500 <= o <= 0x259F) || # 罫線・ブロック要素
        (0x25A0 <= o <= 0x25FF) || # 幾何学模様
        (0x2800 <= o <= 0x28FF) || # 点字 (AAで多用される)
        (0xFF66 <= o <= 0xFF9D) || # 半角カナ
        o == 0x3000 ||             # 全角スペース
        o == 0xFF3F ||             # ＿
        o == 0xFFE3 ||             # ￣
        o == 0xFF0F ||             # ／
        o == 0xFF3C ||             # ＼
        o == 0xFF5C ||             # ｜
        o == 0x2015                # ―
    end

    # aa_line? は行がAA (アスキーアート) らしいかを判定する。
    # AA文字が半分以上を占める4文字以上の行をAAとみなす。
    def self.aa_line?(line : String) : Bool
      chars = line.strip.chars
      return false if chars.size < 4
      aa = chars.count { |c| aa_char?(c) }
      aa * 2 >= chars.size
    end

    # encoded_length は www-form エンコード後のバイト数を数える
    # (安全なASCIIは1、それ以外は1バイトあたり3 (%XX) として概算)。
    def self.encoded_length(s : String) : Int32
      total = 0
      s.each_char do |c|
        if c.ascii? && (c.alphanumeric? || c == '-' || c == '_' || c == '.' || c == '~' || c == ' ')
          total += 1
        else
          total += c.bytesize * 3
        end
      end
      total
    end

    # protect は URL とアンカーを番兵に置き換え、{置換後テキスト, 原文リスト} を返す。
    def self.protect(text : String) : Tuple(String, Array(String))
      tokens = [] of String
      replacer = ->(matched : String) do
        tokens << matched
        "\u{E000}#{tokens.size - 1}\u{E001}"
      end
      guarded = text.gsub(URL_PATTERN) { |m| replacer.call(m) }
      guarded = guarded.gsub(ANCHOR_PATTERN) { |m| replacer.call(m) }
      {guarded, tokens}
    end

    SENTINEL_PATTERN = Regex.new("\u{E000}(\\d+)[\u{E000}\u{E001}]")

    # restore は番兵を原文に戻す。番兵が1つでも欠けていれば nil を返す。
    # 閉じ側の文字は U+E001 のほか、中国語訳で化けた U+E000 も受け付ける。
    def self.restore(text : String, tokens : Array(String)) : String?
      result = text
      tokens.each_with_index do |tok, i|
        pattern = Regex.new("\u{E000}#{i}[\u{E000}\u{E001}]")
        return nil unless result.matches?(pattern)
        result = result.gsub(pattern, tok)
      end
      result
    end

    # sentinels_in はテキストに含まれる番兵の番号一覧を返す (断片ごとの生存確認用)。
    def self.sentinels_in(text : String) : Array(Int32)
      text.scan(SENTINEL_PATTERN).map { |m| m[1].to_i }
    end

    # split_chunks はテキストを、エンコード長が limit 以下になる断片に分割する。
    # 改行・文末 (。．！？) を優先して区切り、それでも長い断片は文字単位で割る。
    # 断片を連結すると原文に戻る。
    def self.split_chunks(text : String, limit : Int32 = ENCODED_LIMIT) : Array(String)
      pieces = [] of String
      text.split('\n').each_with_index do |line, li|
        seg = li == 0 ? line : "\n" + line
        # 文単位に粗く割る (区切り文字は前の文に付ける)
        buf = ""
        seg.each_char do |c|
          buf += c
          if c == '。' || c == '．' || c == '！' || c == '？'
            pieces << buf
            buf = ""
          end
        end
        pieces << buf unless buf.empty?
      end

      chunks = [] of String
      current = ""
      pieces.each do |piece|
        if encoded_length(piece) > limit
          unless current.empty?
            chunks << current
            current = ""
          end
          chunks.concat(hard_split(piece, limit))
        elsif encoded_length(current + piece) <= limit
          current += piece
        else
          chunks << current
          current = piece
        end
      end
      chunks << current unless current.empty?
      chunks
    end

    private def self.hard_split(text : String, limit : Int32) : Array(String)
      chunks = [] of String
      current = ""
      current_len = 0
      text.each_char do |c|
        cl = encoded_length(c.to_s)
        if current_len + cl > limit && !current.empty?
          chunks << current
          current = ""
          current_len = 0
        end
        current += c
        current_len += cl
      end
      chunks << current unless current.empty?
      chunks
    end

    # parse_gtx_response は gtx の応答JSONから訳文を取り出す。失敗時は nil。
    def self.parse_gtx_response(body : String) : String?
      data = JSON.parse(body)
      segments = data.as_a[0].as_a
      String.build do |io|
        segments.each do |seg|
          if piece = seg.as_a[0]?.try(&.as_s?)
            io << piece
          end
        end
      end
    rescue
      nil
    end

    def self.default_cache_dir : String
      xdg = ENV["XDG_CACHE_HOME"]?
      base = (xdg && !xdg.empty?) ? xdg : File.join(Path.home.to_s, ".cache")
      File.join(base, "x5ch")
    end

    class Translator
      getter lang : String
      getter translated_count : Int32 = 0
      getter failed_count : Int32 = 0
      getter cache_hits : Int32 = 0
      # aborted? はレート制限で打ち切り済みかどうか。
      getter? aborted : Bool = false
      # jobs は同時に処理する件数 (1 = 直列、最大 MAX_JOBS)。
      getter jobs : Int32

      @cache : Hash(String, String)?
      @cache_path : String
      @last_request_at : Time? = nil
      @state_mutex = Mutex.new
      @rate_mutex = Mutex.new

      # fetcher はテスト差し替え用 (URLを受け取り応答本文を返す手続き)。
      # retry_base は再試行の初回待ち秒数 (テストでは0にする)。
      # jobs は 1..MAX_JOBS に丸める。
      def initialize(
        @lang : String,
        @interval : Float64 = 1.0,
        use_cache : Bool = true,
        cache_dir : String? = nil,
        @fetcher : Proc(String, String)? = nil,
        @retry_base : Float64 = 1.0,
        jobs : Int32 = 1,
      )
        @jobs = jobs.clamp(1, MAX_JOBS)
        dir = cache_dir || Translate.default_cache_dir
        @cache_path = File.join(dir, "translate_#{@lang}.jsonl")
        if use_cache
          @cache = load_cache(@cache_path)
        end
      end

      # translate は1件のテキストを翻訳する。最終失敗時は空文字を返す。
      # 空白だけのテキストはそのまま返し、集計にも数えない。
      # レート制限に当たった場合は RateLimitedError を投げる (以降も投げ続ける)。
      # 並行 (translate_batch) から呼ばれてもよいよう、共有状態は mutex で守る。
      def translate(text : String) : String
        raise RateLimitedError.new("gtx レート制限のため打ち切り済み") if @aborted
        return text if text.strip.empty?

        if cache = @cache
          hit = @state_mutex.synchronize { cache[text]? }
          if hit
            @state_mutex.synchronize { @cache_hits += 1 }
            return hit
          end
        end

        result = translate_uncached(text)
        if result.nil?
          @state_mutex.synchronize { @failed_count += 1 }
          return ""
        end

        @state_mutex.synchronize do
          @translated_count += 1
          store_cache(text, result)
        end
        result
      end

      # translate_batch は複数件をまとめて翻訳し、入力順の結果を返す。
      # 戻り値の nil は「レート制限で打ち切られ、着手されなかった」件。
      # 失敗した件は "" (translate と同じ)。レート制限でも例外は投げず、
      # 完了分を返して aborted? が真になる (呼び出し側はそれを見て知らせる)。
      # on_progress には完了件数がその都度渡る。
      def translate_batch(texts : Array(String), on_progress : Proc(Int32, Nil)? = nil) : Array(String?)
        results = Array(String?).new(texts.size) { nil }
        return results if texts.empty?

        if @jobs <= 1 || texts.size == 1
          done = 0
          texts.each_with_index do |t, i|
            break if @aborted
            begin
              results[i] = translate(t)
            rescue RateLimitedError
              break
            end
            done += 1
            on_progress.try &.call(done)
          end
          return results
        end

        cursor = 0
        completed = 0
        finish = Channel(Nil).new
        @jobs.times do
          spawn do
            loop do
              idx = @state_mutex.synchronize do
                if @aborted || cursor >= texts.size
                  nil
                else
                  i = cursor
                  cursor += 1
                  i
                end
              end
              break if idx.nil?
              begin
                results[idx] = translate(texts[idx])
              rescue RateLimitedError
                # この件は未翻訳 (nil) のまま。以降の割り当ても止まる。
              end
              unless @aborted
                @state_mutex.synchronize do
                  completed += 1
                  on_progress.try &.call(completed)
                end
              end
            end
            finish.send(nil)
          end
        end
        @jobs.times { finish.receive }
        results
      end

      private def translate_uncached(text : String) : String?
        # 行ブロックに分ける: AA行の連続はそのまま、他の行はまとめて翻訳する。
        blocks = [] of Tuple(Bool, String) # {is_aa, text}
        text.split('\n').each do |line|
          is_aa = Translate.aa_line?(line)
          if !blocks.empty? && blocks.last[0] == is_aa
            blocks[-1] = {is_aa, blocks.last[1] + "\n" + line}
          else
            blocks << {is_aa, line}
          end
        end

        out = [] of String
        blocks.each do |(is_aa, block)|
          if is_aa || block.strip.empty?
            out << block
          else
            translated = translate_prose(block)
            return nil if translated.nil?
            out << translated
          end
        end
        out.join("\n")
      end

      private def translate_prose(text : String) : String?
        # gtx は前後の改行を落とすため、切り離して付け直す (HN版と同じ)。
        leading = text[/\A\n*/].size
        trailing = text[/\n*\z/].size
        core = text.strip('\n')
        return text if core.strip.empty?

        guarded, tokens = Translate.protect(core)
        chunks = Translate.split_chunks(guarded)

        translated_chunks = [] of String
        chunks.each do |chunk|
          translated = gtx_translate(chunk)
          return nil if translated.nil?
          # この断片にあった番兵が訳文に残っていなければ、断片ごと原文に戻す。
          expected = Translate.sentinels_in(chunk)
          survived = Translate.sentinels_in(translated)
          translated_chunks << (expected.all? { |i| survived.includes?(i) } ? translated : chunk)
        end

        restored = Translate.restore(translated_chunks.join, tokens)
        restored = core if restored.nil?
        "\n" * leading + restored + "\n" * trailing
      end

      private def gtx_translate(chunk : String) : String?
        raise RateLimitedError.new("gtx レート制限のため打ち切り済み") if @aborted
        url = "#{GTX_ENDPOINT}?client=gtx&sl=ja&tl=#{URI.encode_www_form(@lang)}&dt=t&q=#{URI.encode_www_form(chunk)}"

        (MAX_RETRIES + 1).times do |attempt|
          enforce_interval
          body =
            begin
              fetch(url)
            rescue ex : RateLimitedError
              # レート制限: 以降は確実に失敗するので全体を打ち切る。
              @aborted = true
              raise ex
            rescue ContentError
              # 文が原因の失敗: 再試行しても同じなので即失敗。
              return nil
            rescue
              # 通信の一過性の失敗: 下で倍々リトライする。
              nil
            end
          if body
            parsed = Translate.parse_gtx_response(body)
            # 応答が壊れている・訳文が空の場合も文が原因とみなし即失敗。
            return (parsed && !parsed.empty?) ? parsed : nil
          end
          sleep (@retry_base * (1 << attempt)).seconds if attempt < MAX_RETRIES
        end
        nil
      end

      # enforce_interval はリクエスト開始の間隔を全体で空ける。
      # 並行時も送信開始が詰まらないよう、判定と待ちは mutex の中で行う。
      private def enforce_interval : Nil
        @rate_mutex.synchronize do
          if last = @last_request_at
            elapsed = Time.utc - last
            wait = @interval.seconds - elapsed
            sleep wait if wait > Time::Span.zero
          end
          @last_request_at = Time.utc
        end
      end

      private def fetch(url : String) : String
        if fetcher = @fetcher
          return fetcher.call(url)
        end

        uri = URI.parse(url)
        host = uri.host
        raise "gtx URLが不正です" unless host

        client = HTTP::Client.new(host, uri.port, tls: uri.scheme == "https")
        client.connect_timeout = 30.seconds
        client.read_timeout = 30.seconds
        begin
          response = client.get(uri.request_target)
          case response.status_code
          when 200
            response.body
          when 429
            raise RateLimitedError.new("gtx レート制限 (HTTP 429)")
          when 400..499
            raise ContentError.new("gtx HTTP Error: #{response.status_code}")
          else
            # 5xx等は一過性として扱い、呼び出し側で再試行する。
            raise "gtx HTTP Error: #{response.status_code}"
          end
        ensure
          client.close
        end
      end

      private def load_cache(path : String) : Hash(String, String)
        cache = {} of String => String
        return cache unless File.exists?(path)

        File.each_line(path) do |line|
          line = line.strip
          next if line.empty?
          begin
            obj = JSON.parse(line)
            src = obj["src"]?.try(&.as_s?)
            dst = obj["dst"]?.try(&.as_s?)
            cache[src] = dst if src && dst
          rescue JSON::ParseException
            # 壊れた行は読み飛ばす
          end
        end
        cache
      end

      private def store_cache(src : String, dst : String) : Nil
        if cache = @cache
          cache[src] = dst
          begin
            FileUtils.mkdir_p(File.dirname(@cache_path))
            File.open(@cache_path, "a") do |f|
              f.puts({src: src, dst: dst}.to_json)
            end
          rescue
            # キャッシュ保存の失敗は翻訳自体の失敗にしない
          end
        end
      end
    end
  end
end

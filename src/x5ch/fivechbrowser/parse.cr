require "html"
require "./types"

module X5ch
  module FivechBrowser
    # HTMLタグ除去用パターン。search.go/export.go でも共有される想定なのでここで公開定数化。
    HTML_TAG_PATTERN = /<[^>]+>/

    POST_CHUNK_SPLIT_PATTERN = /<div\s+[^>]*class=["'][^"']*clear post[^"']*["'][^>]*>/

    # 現行read.cgiでは postid は button要素、date は time要素、uid は button要素に
    # 移り、span.postusername / div.post-content にも属性が増えた。要素種別と
    # 追加属性を決め打ちせず、class名で探す (Go/Python/Rust版の修正と同じ方針)。
    POST_ID_PATTERN       = /<[a-zA-Z]+[^>]*class="postid"[^>]*>\s*(\d+)/
    # Crystalの正規表現リテラルの `m` 修飾子はGoの `(?s)` と同じ「.が改行にもマッチする」意味
    # (RubyのOnigmo由来。多くの言語の「複数行モード」とは異なる点に注意)。
    POST_USERNAME_PATTERN = /<span\s+[^>]*class="postusername"[^>]*>(.+?)<\/span>/m
    POST_DATE_PATTERN     = /<[a-zA-Z]+[^>]*class="date"[^>]*>([^<]+)/
    POST_UID_PATTERN      = /<[a-zA-Z]+[^>]*class="uid"[^>]*>\s*(ID:[^\s<]+)/
    POST_CONTENT_PATTERN  = /<div\s+[^>]*class="post-content"[^>]*>(.*?)<\/div>/m
    POST_CONTENT_FALLBACK = /<div\s+[^>]*class="post-content"[^>]*>(.*)/m
    TRAILING_DIV_PATTERN  = /<\/div>\s*$/

    DATA_ID_ATTR_PATTERN     = /data-id="(\d+)"/
    ID_ATTR_PATTERN          = /\sid="(\d+)"/
    DATA_USERID_ATTR_PATTERN = /data-userid="([^"]+)"/

    # post_chunks はHTMLをレス単位に切り分け、開始タグ(div.clear.post)と
    # その中身を組にして返す。splitだけでは開始タグが捨てられ、
    # data-id / data-userid 属性が読めなくなるため、タグも一緒に保持する。
    def self.post_chunks(html : String) : Array({String, String})
      tags = [] of String
      html.scan(POST_CHUNK_SPLIT_PATTERN) { |m| tags << m[0] }
      chunks = html.split(POST_CHUNK_SPLIT_PATTERN)
      chunks = chunks.size > 0 ? chunks[1..] : chunks
      pairs = [] of {String, String}
      chunks.each_with_index do |chunk, i|
        pairs << {i < tags.size ? tags[i] : "", chunk}
      end
      pairs
    end

    # post_num はレス番号を取り出す (Python版 parse.py の post_num に対応)。
    # 要素から取れない場合は開始タグの data-id / id 属性を使う。0は「取れない」。
    def self.post_num(open_tag : String, chunk : String) : Int32
      if m = POST_ID_PATTERN.match(chunk)
        return m[1].to_i
      end
      if m = DATA_ID_ATTR_PATTERN.match(open_tag)
        return m[1].to_i
      end
      if m = ID_ATTR_PATTERN.match(open_tag)
        return m[1].to_i
      end
      0
    end

    # post_date_text は投稿日時文字列を取り出す (post_date_text に対応)。
    def self.post_date_text(chunk : String) : String
      if m = POST_DATE_PATTERN.match(chunk)
        return m[1].strip
      end
      ""
    end

    # post_uid_text は "ID:xxxx" 形式の投稿者IDを取り出す (post_uid_text に対応)。
    # 現行では開始タグの data-userid 属性が最も確実。無い場合は .uid 要素の
    # 先頭にあるIDトークンを抜く。
    def self.post_uid_text(open_tag : String, chunk : String) : String
      if m = DATA_USERID_ATTR_PATTERN.match(open_tag)
        return m[1].strip
      end
      if m = POST_UID_PATTERN.match(chunk)
        return m[1]
      end
      ""
    end

    # 5chの「アンチリンク」表記("http://"の先頭hを1文字落として"ttp://"にする慣習)の復元。
    #
    # 原典Ruby版の `/(^|[^h])(tps?:\/\/)/` にはバグがあり、"http://"のような
    # 既に正しい文字列まで壊してしまう("hthtp://"になる)ことを実測で確認した。
    # Go版はこれを負の後読み `(?<!h)(ttps?://)` に書き直して修正しており、
    # Crystal版も標準の Regex(PCRE) でこの正しい方を踏襲する。
    H_RESTORE_PATTERN = /(?<!h)(ttps?:\/\/)/

    def self.parse_posts(html : String) : Array(Post)
      posts = [] of Post

      post_chunks(html).each do |(open_tag, chunk)|
        num = post_num(open_tag, chunk)
        next if num == 0

        name = "名無し"
        if m = POST_USERNAME_PATTERN.match(chunk)
          name = m[1].gsub(HTML_TAG_PATTERN, "").strip
        end

        date = "#{post_date_text(chunk)} #{post_uid_text(open_tag, chunk)}"

        message = ""
        if m = POST_CONTENT_PATTERN.match(chunk)
          message = m[1]
        elsif m = POST_CONTENT_FALLBACK.match(chunk)
          message = m[1].gsub(TRAILING_DIV_PATTERN, "")
        end

        raw_msg = message
        raw_msg = raw_msg.gsub("<br>", "\n")
        raw_msg = raw_msg.gsub(HTML_TAG_PATTERN, " ")
        raw_msg = HTML.unescape(raw_msg)
        raw_msg = raw_msg.strip

        clean_message = raw_msg.gsub(H_RESTORE_PATTERN) { |m| "h#{m}" }

        posts << Post.new(num: num, name: name, date: date, message: clean_message)
      end

      posts
    end
  end
end
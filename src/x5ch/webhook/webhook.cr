require "http/client"
require "json"
require "uri"
require "../fivechbrowser/types"
require "../discord/manager" # split_by_runes を再利用する (Python版 webhook.py と同じ配置)

module X5ch
  # Webhook は Discord Webhook 送信を担当する。
  # discord モジュール (Bot API方式) とは独立した、より簡易な送信経路。
  #
  # Botトークンもスレッド作成も不要で、指定したチャンネルのWebhook URLへ直接
  # メッセージをPOSTするだけ。複数URLを指定した場合は全URLへ同一内容を
  # ブロードキャストする。
  # (Go版 webhook パッケージ / Python版 webhook.py と同一仕様)
  module Webhook
    class WebhookError < Exception
    end

    # 投稿と投稿の間の送信間隔。
    MESSAGE_INTERVAL = 1.second

    MAX_CONTENT_RUNES = 2000 # Discord のメッセージ上限
    CHUNK_RUNES       = 1900 # 分割送信時の1チャンクの文字数
    CHUNK_INTERVAL    = 0.5.seconds

    # load_webhook_urls は webhook URL一覧を読み込む。JSON配列・改行区切りテキストの
    # どちらにも対応する (`#`始まりの行はコメントとして無視)。
    # ファイルが無ければ空リストを返す。
    def self.load_webhook_urls(path : String) : Array(String)
      text =
        begin
          File.read(path)
        rescue
          return [] of String
        end
      text = text.strip
      return [] of String if text.empty?

      parsed =
        begin
          JSON.parse(text)
        rescue JSON::ParseException
          nil
        end
      if arr = parsed.try(&.as_a?)
        return arr.map { |u| (u.as_s? || u.raw.to_s).strip }.reject(&.empty?)
      end

      text.lines.map(&.strip).reject { |line| line.empty? || line.starts_with?("#") }
    end

    # format_post は1レスを送信文面に整形する (Bot API版と同じフォーマット)。
    def self.format_post(post : X5ch::FivechBrowser::Post) : String
      "**#{post.num}** : #{post.name} : #{post.date}\n#{post.message}"
    end

    def self.post_once(url : String, content : String) : Nil
      body = {content: content}.to_json

      loop do
        response = post_http(url, body)
        status = response.status_code

        if status == 429
          retry_after = 1.0
          begin
            v = JSON.parse(response.body)["retry_after"]?.try(&.as_f?)
            retry_after = v if v && v > 0
          rescue JSON::ParseException
            # retry_after が読めなければ既定の1秒で再試行する
          end
          sleep retry_after.seconds
          next
        end

        if status >= 400
          raise WebhookError.new("Webhook送信エラー: #{status} #{response.body}")
        end

        return
      end
    end

    private def self.post_http(url : String, body : String) : HTTP::Client::Response
      uri = URI.parse(url)
      host = uri.host
      raise WebhookError.new("Webhook URLが不正です: #{url}") unless host

      client = HTTP::Client.new(host, uri.port, tls: uri.scheme == "https")
      client.connect_timeout = 30.seconds
      client.read_timeout = 30.seconds
      begin
        client.post(uri.request_target, headers: HTTP::Headers{"Content-Type" => "application/json"}, body: body)
      ensure
        client.close
      end
    end

    # send_to_webhook は1件のメッセージを1つのURLへ送信する (2000字超は自動分割)。
    def self.send_to_webhook(url : String, content : String) : Nil
      if content.size <= MAX_CONTENT_RUNES
        post_once(url, content)
        return
      end

      parts = X5ch::Discord.split_by_runes(content, CHUNK_RUNES)
      parts.each_with_index do |part, i|
        chunk = i < parts.size - 1 ? part + "\n(続く...)" : part
        post_once(url, chunk)
        sleep CHUNK_INTERVAL
      end
    end

    # broadcast_post は1件の投稿を全URLへブロードキャストする。
    # 送信に失敗したURLの一覧を返す。
    def self.broadcast_post(urls : Array(String), post : X5ch::FivechBrowser::Post) : Array(String)
      content = format_post(post)
      failed = [] of String
      urls.each do |url|
        begin
          send_to_webhook(url, content)
        rescue
          failed << url
        end
      end
      failed
    end

    # broadcast_posts は複数の投稿を、1件ずつ全URLへ順にブロードキャストする。
    # 戻り値は {webhook_url: [送信失敗したpost.numのリスト]} の形。
    def self.broadcast_posts(urls : Array(String), posts : Array(X5ch::FivechBrowser::Post)) : Hash(String, Array(Int32))
      broadcast_posts(urls, posts, MESSAGE_INTERVAL)
    end

    def self.broadcast_posts(urls : Array(String), posts : Array(X5ch::FivechBrowser::Post), interval : Time::Span) : Hash(String, Array(Int32))
      failures = {} of String => Array(Int32)
      urls.each { |u| failures[u] = [] of Int32 }
      posts.each do |post|
        broadcast_post(urls, post).each do |u|
          failures[u] << post.num
        end
        sleep interval
      end
      failures
    end
  end
end

require "json"
require "./config"
require "../fivechbrowser/types"
require "../webhook/webhook"

module X5ch
  module Cmd
    # WebhookEnvelope は webhook-send の出力封筒。
    class WebhookEnvelope
      include JSON::Serializable

      property ok : Bool
      @[JSON::Field(key: "sent_threads")]
      property sent_threads : Int32
      @[JSON::Field(key: "sent_posts")]
      property sent_posts : Int32
      property failures : Hash(String, Array(String))

      def initialize(@ok : Bool, @sent_threads : Int32, @sent_posts : Int32, @failures : Hash(String, Array(String)))
      end
    end

    private def self.webhook_json_str(m : Hash(String, JSON::Any), key : String) : String
      m[key]?.try(&.as_s?) || ""
    end

    private def self.webhook_json_int(m : Hash(String, JSON::Any), key : String) : Int32
      v = m[key]?
      return 0 unless v
      v.as_i? || v.as_f?.try(&.to_i) || 0
    end

    # `x5ch webhook-send <json_file|-> [--webhook-url URL ...]` を処理する。
    #
    # `export`/`export-batch`が出力したJSON(単一ExportResult、または
    # {threads}形式のどちらも可)を読み込み、各スレッドのposts配列を
    # 1件ずつ、指定した(または設定ファイルの)全webhook URLへブロードキャストする。
    def self.run_webhook_send_command(args : Array(String)) : Nil
      urls_override = [] of String
      positional = [] of String

      i = 0
      while i < args.size
        arg = args[i]
        if arg == "--webhook-url"
          i += 1
          urls_override << args[i] if i < args.size
        elsif arg.starts_with?("--webhook-url=")
          urls_override << arg.split("=", 2)[1]
        else
          positional << arg
        end
        i += 1
      end

      if positional.empty?
        STDERR.puts "使い方: x5ch webhook-send <json_file|-> [--webhook-url URL ...]"
        STDERR.puts "例:     x5ch export ... | x5ch webhook-send -"
        exit(1)
      end
      json_path = positional[0]

      raw =
        if json_path == "-"
          STDIN.gets_to_end
        else
          begin
            File.read(json_path)
          rescue ex
            STDERR.puts "ファイル読み込みエラー: #{ex.message}"
            exit(1)
          end
        end

      data =
        begin
          JSON.parse(raw)
        rescue ex : JSON::ParseException
          STDERR.puts "JSON解析エラー: #{ex.message}"
          exit(1)
        end

      cfg = load_config
      urls = urls_override.empty? ? X5ch::Webhook.load_webhook_urls(cfg.webhook_urls_file) : urls_override
      if urls.empty?
        STDERR.puts "webhook URLが指定/設定されていません"
        STDERR.puts "--webhook-url で指定するか、#{cfg.webhook_urls_file} を用意してください"
        exit(1)
      end

      thread_entries = nil.as(Array(JSON::Any)?)
      if obj = data.as_h?
        if obj.has_key?("threads")
          thread_entries = obj["threads"].as_a? || [] of JSON::Any
        elsif obj.has_key?("posts")
          thread_entries = [data]
        end
      end
      unless thread_entries
        STDERR.puts "未対応のJSON形式です(export/export-batchが出力したJSONを指定してください)"
        exit(1)
      end
      entries = thread_entries

      total_sent = 0
      all_failures = {} of String => Array(String)

      entries.each do |entry|
        entry_obj = entry.as_h?
        next unless entry_obj

        posts_raw = entry_obj["posts"]?.try(&.as_a?) || [] of JSON::Any
        next if posts_raw.empty?

        thread_title = ""
        if th = entry_obj["thread"]?.try(&.as_h?)
          thread_title = th["title"]?.try(&.as_s?) || ""
        end

        posts = posts_raw.map do |pr|
          p = pr.as_h? || {} of String => JSON::Any
          name = webhook_json_str(p, "author_name_display")
          name = "名無し" if name.empty?
          date = webhook_json_str(p, "posted_at")
          date = webhook_json_str(p, "posted_at_raw") if date.empty?
          message = webhook_json_str(p, "body_display")
          message = webhook_json_str(p, "body_raw") if message.empty?
          X5ch::FivechBrowser::Post.new(
            num: webhook_json_int(p, "num"),
            name: name,
            date: date,
            message: message,
          )
        end

        failures = X5ch::Webhook.broadcast_posts(urls, posts)
        total_sent += posts.size
        failures.each do |url, nums|
          nums.each do |n|
            (all_failures[url] ||= [] of String) << "#{thread_title}##{n}"
          end
        end
      end

      puts WebhookEnvelope.new(
        ok: all_failures.empty?,
        sent_threads: entries.size,
        sent_posts: total_sent,
        failures: all_failures,
      ).to_pretty_json
      exit(1) unless all_failures.empty?
    end
  end
end

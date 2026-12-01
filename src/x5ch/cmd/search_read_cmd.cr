require "json"
require "../fivechbrowser/interfaces"
require "../fivechbrowser/browser"
require "../translate/translate"
require "./config"

module X5ch
  module Cmd
    # NullHistory は永続化を一切行わないダミーのHistoryStore実装。
    # search/read/export のような使い捨てCLIコマンドでは閲覧履歴を参照・更新する必要が無いが、
    # SearchGlobal や GetThreadData(内部でDetectAndAddNextThreadも動く)は
    # HistoryStore を実際に呼び出すため、必ずこのno-op実装を使う。
    class NullHistory
      include X5ch::FivechBrowser::HistoryStore

      def get_last_read(board_url : String, dat_file : String) : Int32
        0
      end

      def exists?(board_url : String, dat_file : String) : Bool
        false
      end

      def add_new_thread(title : String, board_url : String, dat_file : String) : Nil
      end
    end

    class JsonSearchResult
      include JSON::Serializable
      property title : String
      @[JSON::Field(key: "title_translated", emit_null: false)]
      property title_translated : String?
      property count : Int32
      @[JSON::Field(key: "board_url")]
      property board_url : String
      @[JSON::Field(key: "dat_file")]
      property dat_file : String
      property url : String

      def initialize(@title, @count, @board_url, @dat_file, @url, @title_translated : String? = nil)
      end
    end

    class JsonThread
      include JSON::Serializable
      property title : String
      @[JSON::Field(key: "title_translated", emit_null: false)]
      property title_translated : String?
      @[JSON::Field(key: "board_url")]
      property board_url : String
      @[JSON::Field(key: "dat_file")]
      property dat_file : String
      property count : Int32

      def initialize(@title, @board_url, @dat_file, @count, @title_translated : String? = nil)
      end
    end

    class JsonPost
      include JSON::Serializable
      property num : Int32
      property name : String
      property date : String
      property message : String
      @[JSON::Field(key: "message_translated", emit_null: false)]
      property message_translated : String?

      def initialize(@num, @name, @date, @message, @message_translated : String? = nil)
      end
    end

    # TranslationSummary は --translate 指定時の集計 (封筒の "translation" キー)。
    class TranslationSummary
      include JSON::Serializable
      property lang : String
      property translated : Int32
      property failed : Int32
      @[JSON::Field(key: "cache_hits")]
      property cache_hits : Int32

      def initialize(@lang, @translated, @failed, @cache_hits)
      end
    end

    # JsonEnvelope は search/read サブコマンド共通の出力封筒。成功/失敗を明示する。
    class JsonEnvelope
      include JSON::Serializable
      property ok : Bool
      @[JSON::Field(emit_null: false)]
      property error : String?
      @[JSON::Field(key: "error_type", emit_null: false)]
      property error_type : String?
      # BrowserErrorが実際に失敗したURLを持っている場合にのみ埋まる(診断用)。
      @[JSON::Field(key: "error_url", emit_null: false)]
      property error_url : String?
      @[JSON::Field(emit_null: false)]
      property results : Array(JsonSearchResult)?
      @[JSON::Field(emit_null: false)]
      property thread : JsonThread?
      @[JSON::Field(emit_null: false)]
      property posts : Array(JsonPost)?
      @[JSON::Field(emit_null: false)]
      property translation : TranslationSummary?

      def initialize(
        @ok : Bool,
        @error : String? = nil,
        @error_type : String? = nil,
        @error_url : String? = nil,
        @results : Array(JsonSearchResult)? = nil,
        @thread : JsonThread? = nil,
        @posts : Array(JsonPost)? = nil,
        @translation : TranslationSummary? = nil,
      )
      end
    end

    # エラーを "thread_gone" / "network" / "other" に分類する。
    def self.classify_error_type(ex : Exception) : String
      return "thread_gone" if ex.is_a?(X5ch::FivechBrowser::ThreadGoneError)
      return "network" if ex.is_a?(X5ch::FivechBrowser::NetworkFetchError)
      "other"
    end

    # BrowserError(の派生含む)が失敗対象のURLを持っていればそれを返す。診断用。
    def self.extract_error_url(ex : Exception) : String?
      ex.is_a?(X5ch::FivechBrowser::BrowserError) ? ex.url : nil
    end

    def self.write_envelope(env : JsonEnvelope, io : IO = STDOUT) : Nil
      io.puts(env.to_pretty_json)
    end

    # `x5ch search <keyword> [--backend auto|find|ff5ch] [--sort asis|new|count]
    #   [--translate LANG] [--interval SEC] [--jobs N] [--no-cache]` を処理する。
    def self.run_search_command(args : Array(String)) : Nil
      backend = "auto"
      sort_mode = "asis"
      translate_lang : String? = nil
      interval = 1.0
      jobs = 1
      use_cache = true
      rest = [] of String

      i = 0
      while i < args.size
        if args[i] == "--backend" && i + 1 < args.size
          backend = args[i + 1]
          i += 2
        elsif args[i] == "--sort" && i + 1 < args.size
          sort_mode = args[i + 1]
          i += 2
        elsif args[i] == "--translate" && i + 1 < args.size
          translate_lang = args[i + 1]
          i += 2
        elsif args[i] == "--interval" && i + 1 < args.size
          interval = args[i + 1].to_f? || 1.0
          i += 2
        elsif args[i] == "--jobs" && i + 1 < args.size
          jobs = args[i + 1].to_i? || 1
          i += 2
        elsif args[i] == "--no-cache"
          use_cache = false
          i += 1
        else
          rest << args[i]
          i += 1
        end
      end

      if rest.empty?
        write_envelope(JsonEnvelope.new(ok: false, error: "使い方: x5ch search <keyword> [--backend auto|find|ff5ch] [--sort asis|new|count] [--translate LANG] [--interval SEC] [--jobs N] [--no-cache]", error_type: "other"), STDERR)
        exit(1)
      end
      keyword = rest[0]

      cfg = load_config
      browser = X5ch::FivechBrowser::Browser.new(cfg.user_agent, NullHistory.new, cfg.cache_expiration)

      results =
        begin
          found = browser.search_global(keyword, backend)
          X5ch::FivechBrowser.sort_results(found, sort_mode)
        rescue ex
          write_envelope(JsonEnvelope.new(ok: false, error: ex.message || "", error_type: classify_error_type(ex), error_url: extract_error_url(ex)), STDERR)
          exit(1)
        end

      translator = nil
      translated_titles = [] of String?
      if lang = translate_lang
        translator = Translate::Translator.new(lang, interval, use_cache: use_cache, jobs: jobs)
        if jobs > 1
          done = 0
          progress = ->(n : Int32) do
            done = n
            STDERR.puts "[翻訳] #{n}/#{results.size} 件 完了 (失敗 #{translator.failed_count} 件)"
            nil
          end
          batch = translator.translate_batch(results.map(&.title), progress)
          results.each_with_index do |r, idx|
            translated_titles << (r.title.strip.empty? ? nil : batch[idx])
          end
          if translator.aborted?
            STDERR.puts "[翻訳] レート制限 (429) のため翻訳を打ち切りました (#{done}/#{results.size} 件まで処理、残りは未翻訳)"
          end
        else
          done = 0
          begin
            results.each do |r|
              translated_titles << (r.title.strip.empty? ? nil : translator.translate(r.title))
              done += 1
              STDERR.puts "[翻訳] #{done}/#{results.size} 件 完了 (失敗 #{translator.failed_count} 件)"
            end
          rescue ex : Translate::RateLimitedError
            STDERR.puts "[翻訳] レート制限 (429) のため翻訳を打ち切りました (#{done}/#{results.size} 件まで処理、残りは未翻訳)"
          end
        end
      end

      json_results = results.map_with_index do |r, idx|
        JsonSearchResult.new(title: r.title, count: r.count, board_url: r.board_url, dat_file: r.dat_file, url: r.url, title_translated: translated_titles[idx]?)
      end

      summary = nil
      if t = translator
        summary = TranslationSummary.new(lang: t.lang, translated: t.translated_count, failed: t.failed_count, cache_hits: t.cache_hits)
      end

      write_envelope(JsonEnvelope.new(ok: true, results: json_results, translation: summary))
    end

    # `x5ch read <board_url> <dat_file>
    #   [--translate LANG] [--interval SEC] [--jobs N] [--no-cache]` を処理する。
    def self.run_read_command(args : Array(String)) : Nil
      translate_lang : String? = nil
      interval = 1.0
      jobs = 1
      use_cache = true
      rest = [] of String

      i = 0
      while i < args.size
        if args[i] == "--translate" && i + 1 < args.size
          translate_lang = args[i + 1]
          i += 2
        elsif args[i] == "--interval" && i + 1 < args.size
          interval = args[i + 1].to_f? || 1.0
          i += 2
        elsif args[i] == "--jobs" && i + 1 < args.size
          jobs = args[i + 1].to_i? || 1
          i += 2
        elsif args[i] == "--no-cache"
          use_cache = false
          i += 1
        else
          rest << args[i]
          i += 1
        end
      end

      if rest.size < 2
        write_envelope(JsonEnvelope.new(ok: false, error: "使い方: x5ch read <board_url> <dat_file> [--translate LANG] [--interval SEC] [--jobs N] [--no-cache]", error_type: "other"), STDERR)
        exit(1)
      end
      board_url = rest[0]
      dat_file = rest[1]

      cfg = load_config
      browser = X5ch::FivechBrowser::Browser.new(cfg.user_agent, NullHistory.new, cfg.cache_expiration)

      t = X5ch::FivechBrowser::ThreadInfo.new(dat_file: dat_file, board_url: board_url)
      posts =
        begin
          browser.get_thread_data(t)
        rescue ex
          write_envelope(JsonEnvelope.new(ok: false, error: ex.message || "", error_type: classify_error_type(ex), error_url: extract_error_url(ex)), STDERR)
          exit(1)
        end

      translator = nil
      title_translated : String? = nil
      translated_messages = [] of String?
      if lang = translate_lang
        translator = Translate::Translator.new(lang, interval, use_cache: use_cache, jobs: jobs)
        total = posts.size + (t.title.strip.empty? ? 0 : 1)
        if jobs > 1
          done = 0
          progress = ->(n : Int32) do
            done = n
            STDERR.puts "[翻訳] #{n}/#{total} 件 完了 (失敗 #{translator.failed_count} 件)"
            nil
          end
          texts = [] of String
          texts << t.title unless t.title.strip.empty?
          posts.each { |p| texts << p.message }
          batch = translator.translate_batch(texts, progress)
          if t.title.strip.empty?
            translated_messages = batch
          else
            title_translated = batch[0]
            translated_messages = batch[1..]
          end
          if translator.aborted?
            STDERR.puts "[翻訳] レート制限 (429) のため翻訳を打ち切りました (#{done}/#{total} 件まで処理、残りは未翻訳)"
          end
        else
          done = 0
          begin
            unless t.title.strip.empty?
              title_translated = translator.translate(t.title)
              done += 1
              STDERR.puts "[翻訳] #{done}/#{total} 件 完了 (失敗 #{translator.failed_count} 件)"
            end
            posts.each do |p|
              translated_messages << translator.translate(p.message)
              done += 1
              STDERR.puts "[翻訳] #{done}/#{total} 件 完了 (失敗 #{translator.failed_count} 件)"
            end
          rescue ex : Translate::RateLimitedError
            STDERR.puts "[翻訳] レート制限 (429) のため翻訳を打ち切りました (#{done}/#{total} 件まで処理、残りは未翻訳)"
          end
        end
      end

      json_posts = posts.map_with_index do |p, idx|
        JsonPost.new(num: p.num, name: p.name, date: p.date, message: p.message, message_translated: translated_messages[idx]?)
      end

      summary = nil
      if tr = translator
        summary = TranslationSummary.new(lang: tr.lang, translated: tr.translated_count, failed: tr.failed_count, cache_hits: tr.cache_hits)
      end

      write_envelope(JsonEnvelope.new(
        ok: true,
        thread: JsonThread.new(title: t.title, board_url: board_url, dat_file: dat_file, count: posts.size, title_translated: title_translated),
        posts: json_posts,
        translation: summary,
      ))
    end
  end
end
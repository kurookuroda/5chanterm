require "json"
require "./config"
require "./search_read_cmd"
require "../fivechbrowser/browser"
require "../history/manager"
require "../transfer/interfaces"

module X5ch
  module Cmd
    # ExportBatchItem は export-batch の1スレ分の結果。成功/失敗を個別に持つことで、
    # 1スレの失敗(dat落ち・通信エラー等)がバッチ全体を止めないようにする。
    class ExportBatchItem
      include JSON::Serializable

      property ok : Bool
      @[JSON::Field(emit_null: false)]
      property error : String?
      @[JSON::Field(key: "error_type", emit_null: false)]
      property error_type : String?
      @[JSON::Field(emit_null: false)]
      property source : X5ch::FivechBrowser::ExportSource?
      @[JSON::Field(emit_null: false)]
      property thread : X5ch::FivechBrowser::ExportThread?
      @[JSON::Field(emit_null: false)]
      property posts : Array(X5ch::FivechBrowser::ExportPost)?

      def initialize(
        @ok : Bool,
        @error : String? = nil,
        @error_type : String? = nil,
        @source : X5ch::FivechBrowser::ExportSource? = nil,
        @thread : X5ch::FivechBrowser::ExportThread? = nil,
        @posts : Array(X5ch::FivechBrowser::ExportPost)? = nil,
      )
      end
    end

    # ExportBatchResult は export-batch が出力するJSON全体の構造 (Go版 exportBatchResult に対応)。
    class ExportBatchResult
      include JSON::Serializable

      @[JSON::Field(key: "exported_at")]
      property exported_at : String
      property threads : Array(ExportBatchItem)

      def initialize(@exported_at : String, @threads : Array(ExportBatchItem))
      end
    end

    struct BatchTarget
      property board_url : String
      property dat_file : String
      property since_num : Int32 # --incremental時のみ非0

      def initialize(@board_url : String, @dat_file : String, @since_num : Int32 = 0)
      end
    end

    # `x5ch export-batch --source history|queue [--incremental]` を処理する。
    def self.run_export_batch_command(args : Array(String)) : Nil
      source = "history"
      incremental = false

      i = 0
      while i < args.size
        arg = args[i]
        if arg == "--source"
          i += 1
          source = args[i] if i < args.size
        elsif arg.starts_with?("--source=")
          source = arg.split("=", 2)[1]
        elsif arg == "--incremental"
          incremental = true
        end
        i += 1
      end

      cfg = load_config

      targets =
        case source
        when "history"
          load_batch_targets_from_history(cfg.history_file, incremental)
        when "queue"
          load_batch_targets_from_queue(cfg.queue_file)
        else
          STDERR.puts "不明な--source: #{source} (historyまたはqueueを指定)"
          exit(1)
        end

      if targets.empty?
        STDERR.puts "対象のスレッドがありません"
        exit(1)
      end

      browser = X5ch::FivechBrowser::Browser.new(cfg.user_agent, NullHistory.new, cfg.cache_expiration)

      items = [] of ExportBatchItem
      targets.each_with_index do |t, idx|
        STDERR.puts "[#{idx + 1}/#{targets.size}] 取得中: #{t.board_url} #{t.dat_file}"

        begin
          result = browser.export_thread_data(t.board_url, t.dat_file, t.since_num)
          items << ExportBatchItem.new(
            ok: true,
            source: result.source,
            thread: result.thread,
            posts: result.posts,
          )
        rescue ex
          items << ExportBatchItem.new(
            ok: false,
            error: ex.message || "",
            error_type: classify_error_type(ex),
            source: X5ch::FivechBrowser::ExportSource.new(
              provider: "5ch",
              board_url: t.board_url,
              dat_file: t.dat_file,
              thread_url: "",
              scraped_at: "",
            ),
          )
        end
      end

      batch = ExportBatchResult.new(
        exported_at: Time.utc.to_s("%Y-%m-%dT%H:%M:%SZ"),
        threads: items,
      )
      puts batch.to_pretty_json
    end

    def self.load_batch_targets_from_history(history_file : String, incremental : Bool) : Array(BatchTarget)
      mgr = X5ch::History::Manager.new(history_file)

      mgr.get_recent_threads.map do |r|
        BatchTarget.new(
          board_url: r.thread_info.board_url,
          dat_file: r.thread_info.dat_file,
          since_num: incremental ? r.thread_info.last_read : 0,
        )
      end
    end

    # load_batch_targets_from_queue はキューファイル(Transfer::Workerが永続化するもの)から対象を読む。
    # フィールド形状を独自定義せず Transfer::Task をそのまま使うことで、
    # 将来 Task の形が変わってもここが追従し忘れて壊れることがないようにしている。
    def self.load_batch_targets_from_queue(queue_file : String) : Array(BatchTarget)
      return [] of BatchTarget unless File.exists?(queue_file)

      body =
        begin
          File.read(queue_file)
        rescue ex
          STDERR.puts "キューファイル読み込みエラー: #{ex.message}"
          exit(1)
        end

      tasks =
        begin
          Array(X5ch::Transfer::Task).from_json(body)
        rescue ex : JSON::ParseException
          STDERR.puts "キューファイル解析エラー: #{ex.message}"
          exit(1)
        end

      tasks.map do |t|
        BatchTarget.new(board_url: t.board_url, dat_file: t.dat_file)
      end
    end
  end
end

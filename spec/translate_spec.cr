require "./spec_helper"
require "json"
require "uri"
require "file_utils"

# 偽の gtx 応答を作る: クエリ q を取り出し、"[訳] " を付けて返す。
# 番兵はそのまま含めて返すので、restore の確認にも使える。
def fake_gtx_echo(url : String) : String
  uri = URI.parse(url)
  q = URI::Params.parse(uri.query || "")["q"]
  JSON.build do |json|
    json.array do
      json.array do
        json.array do
          json.string "[訳] #{q}"
          json.string q
        end
      end
      json.null
      json.string "ja"
    end
  end
end

def make_translator(fetcher : Proc(String, String), cache_dir : String) : X5ch::Translate::Translator
  X5ch::Translate::Translator.new(
    "en",
    interval: 0.0,
    use_cache: true,
    cache_dir: cache_dir,
    fetcher: fetcher,
    retry_base: 0.0,
  )
end

describe X5ch::Translate do
  describe ".encoded_length" do
    it "ASCIIは1、 日本語1文字は9 (3バイト×3) と数える" do
      X5ch::Translate.encoded_length("abc").should eq 3
      X5ch::Translate.encoded_length("あ").should eq 9
      X5ch::Translate.encoded_length("a あ").should eq 11
    end
  end

  describe ".split_chunks" do
    it "短いテキストは1断片のまま" do
      X5ch::Translate.split_chunks("短い文です。").should eq ["短い文です。"]
    end

    it "長い日本語テキストを上限以下に割り、連結すると原文に戻る" do
      text = "あ" * 2000
      chunks = X5ch::Translate.split_chunks(text)
      chunks.size.should be > 1
      chunks.each do |c|
        X5ch::Translate.encoded_length(c).should be <= X5ch::Translate::ENCODED_LIMIT
      end
      chunks.join.should eq text
    end

    it "文の区切りを優先し、連結すると原文に戻る" do
      text = (["これはテストの文です。"] * 100).join("\n") + "\n終わりです！"
      chunks = X5ch::Translate.split_chunks(text)
      chunks.join.should eq text
      chunks.each do |c|
        X5ch::Translate.encoded_length(c).should be <= X5ch::Translate::ENCODED_LIMIT
      end
    end
  end

  describe ".protect / .restore" do
    it "URLとアンカーを番兵に置き換え、元に戻せる" do
      text = "これ見て https://example.com/a?b=1 と >>12 を参照"
      guarded, tokens = X5ch::Translate.protect(text)
      tokens.should eq ["https://example.com/a?b=1", ">>12"]
      guarded.should_not contain "https://"
      guarded.should contain "\u{E000}0\u{E001}"
      guarded.should contain "\u{E000}1\u{E001}"
      X5ch::Translate.restore(guarded, tokens).should eq text
    end

    it "番兵が欠けたテキストの restore は nil" do
      _, tokens = X5ch::Translate.protect("https://example.com を見て")
      X5ch::Translate.restore("番兵が消えた文", tokens).should be_nil
    end

    it "閉じ側が U+E000 に化けた番兵も restore できる (中国語訳で実際に起きる)" do
      text = "これ https://example.com/a と >>7 を見て"
      _, tokens = X5ch::Translate.protect(text)
      mangled = "訳文 \u{E000}0\u{E000} と \u{E000}1\u{E000} です"
      X5ch::Translate.restore(mangled, tokens).should eq "訳文 https://example.com/a と >>7 です"
      X5ch::Translate.sentinels_in(mangled).should eq [0, 1]
    end

    it "URLの直後の句読点は保護対象に含めない" do
      guarded, tokens = X5ch::Translate.protect("詳細は https://example.com/x 。")
      tokens.should eq ["https://example.com/x"]
      guarded.should end_with "。"
    end
  end

  describe ".aa_line?" do
    it "罫線やブロックの多い行をAAと判定する" do
      X5ch::Translate.aa_line?("　┌─────────┐").should be_true
      X5ch::Translate.aa_line?("│今日はいい天気ですね│").should be_false # 日本語が多い行はAA扱いしない
      X5ch::Translate.aa_line?("███████▓▒░").should be_true
    end

    it "普通の文はAAと判定しない" do
      X5ch::Translate.aa_line?("今日は天気がいいですね").should be_false
      X5ch::Translate.aa_line?("短い").should be_false
    end
  end

  describe ".parse_gtx_response" do
    it "区間を連結して訳文を取り出す" do
      body = [[["Hello ", "こんにちは"], ["world", "世界"]], nil, "ja"].to_json
      X5ch::Translate.parse_gtx_response(body).should eq "Hello world"
    end

    it "壊れたJSONでは nil" do
      X5ch::Translate.parse_gtx_response("not json").should be_nil
    end
  end

  describe "Translator" do
    it "翻訳して集計し、2回目はキャッシュから返す" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      calls = 0
      fetcher = ->(url : String) { calls += 1; fake_gtx_echo(url) }
      begin
        tr = make_translator(fetcher, dir)
        tr.translate("猫が好きです").should eq "[訳] 猫が好きです"
        tr.translated_count.should eq 1
        tr.failed_count.should eq 0
        calls.should eq 1

        tr.translate("猫が好きです").should eq "[訳] 猫が好きです"
        tr.cache_hits.should eq 1
        calls.should eq 1 # キャッシュヒット時はリクエストしない

        # 新しい Translator でもファイルキャッシュから読める
        tr2 = make_translator(fetcher, dir)
        tr2.translate("猫が好きです").should eq "[訳] 猫が好きです"
        tr2.cache_hits.should eq 1
        calls.should eq 1
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "URLとアンカーは訳文でも原文のまま残る" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      fetcher = ->(url : String) { fake_gtx_echo(url) }
      begin
        tr = make_translator(fetcher, dir)
        result = tr.translate(">>3 これ https://example.com/z 見て")
        result.should contain "https://example.com/z"
        result.should contain ">>3"
        result.should_not contain "\u{E000}"
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "番兵を落とす応答では、その断片が原文のままになる" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      # 番兵を全部消してしまう偽サーバ
      dropper = ->(url : String) do
        uri = URI.parse(url)
        q = URI::Params.parse(uri.query || "")["q"]
        cleaned = q.gsub(Regex.new("[\u{E000}\u{E001}]\\d?"), "")
        JSON.build do |json|
          json.array do
            json.array do
              json.array do
                json.string cleaned
                json.string q
              end
            end
            json.null
            json.string "ja"
          end
        end
      end
      begin
        tr = make_translator(dropper, dir)
        result = tr.translate("リンク https://example.com/z です")
        result.should eq "リンク https://example.com/z です"
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "AAの行は翻訳せず、地の文だけ訳す" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      fetcher = ->(url : String) { fake_gtx_echo(url) }
      begin
        tr = make_translator(fetcher, dir)
        text = "これはAAです\n███████▓▒░\n以上です"
        result = tr.translate(text)
        result.should contain "███████▓▒░"
        result.should contain "[訳] これはAAです"
        result.should contain "[訳] 以上です"
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "最終失敗では空文字を返し、失敗として数える" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      failing = ->(url : String) : String { raise "network down" }
      begin
        tr = make_translator(failing, dir)
        tr.translate("何か").should eq ""
        tr.failed_count.should eq 1
        tr.translated_count.should eq 0
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "空白だけのテキストはそのまま返し、集計に数えない" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      fetcher = ->(url : String) { fake_gtx_echo(url) }
      begin
        tr = make_translator(fetcher, dir)
        tr.translate("   ").should eq "   "
        tr.translated_count.should eq 0
        tr.failed_count.should eq 0
        tr.cache_hits.should eq 0
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "閉じ側の番兵が U+E000 に化ける応答でも、URLとアンカーが復元される" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      # 中国語訳の gtx が実際にやる化け方を再現する偽サーバ
      # (クエリの番兵の閉じ側 U+E001 を U+E000 に変えて返す)
      mangler = ->(url : String) do
        uri = URI.parse(url)
        q = URI::Params.parse(uri.query || "")["q"]
        mangled_q = q.gsub("\u{E001}", "\u{E000}")
        JSON.build do |json|
          json.array do
            json.array do
              json.array do
                json.string "[訳] #{mangled_q}"
                json.string q
              end
            end
            json.null
            json.string "ja"
          end
        end
      end
      begin
        tr = make_translator(mangler, dir)
        result = tr.translate(">>3 これ https://example.com/z 見て")
        result.should contain "https://example.com/z"
        result.should contain ">>3"
        result.should_not contain "\u{E000}"
        tr.failed_count.should eq 0
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "レート制限 (429) では例外で打ち切り、以降の呼び出しも即例外になる" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      calls = 0
      limited = ->(url : String) : String do
        calls += 1
        raise X5ch::Translate::RateLimitedError.new("429")
      end
      begin
        tr = make_translator(limited, dir)
        expect_raises(X5ch::Translate::RateLimitedError) { tr.translate("何か") }
        tr.aborted?.should be_true
        calls.should eq 1
        # 打ち切り後はリクエストせず即例外
        expect_raises(X5ch::Translate::RateLimitedError) { tr.translate("別の文") }
        calls.should eq 1
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "文が原因の失敗 (ContentError) は再試行せず、その件だけ即失敗になる" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      calls = 0
      content_fail = ->(url : String) : String do
        calls += 1
        raise X5ch::Translate::ContentError.new("400")
      end
      begin
        tr = make_translator(content_fail, dir)
        tr.translate("訳せない文").should eq ""
        tr.failed_count.should eq 1
        calls.should eq 1 # 再試行しない
        tr.aborted?.should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "通信の一過性の失敗は再試行し、途中で直れば成功になる" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      calls = 0
      flaky = ->(url : String) : String do
        calls += 1
        raise "network down" if calls < 3
        fake_gtx_echo(url)
      end
      begin
        tr = make_translator(flaky, dir)
        tr.translate("猫が好きです").should eq "[訳] 猫が好きです"
        calls.should eq 3
        tr.translated_count.should eq 1
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "jobs は 1..2 に丸められる" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      fetcher = ->(url : String) { fake_gtx_echo(url) }
      begin
        X5ch::Translate::Translator.new("en", 0.0, cache_dir: dir, fetcher: fetcher, jobs: 5).jobs.should eq 2
        X5ch::Translate::Translator.new("en", 0.0, cache_dir: dir, fetcher: fetcher, jobs: 0).jobs.should eq 1
        X5ch::Translate::Translator.new("en", 0.0, cache_dir: dir, fetcher: fetcher).jobs.should eq 1
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "translate_batch (jobs=2) は結果を入力順に返し、同時に2件まで処理する" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      in_flight = 0
      max_in_flight = 0
      slow_echo = ->(url : String) : String do
        in_flight += 1
        max_in_flight = Math.max(max_in_flight, in_flight)
        sleep 0.05.seconds
        in_flight -= 1
        fake_gtx_echo(url)
      end
      begin
        tr = X5ch::Translate::Translator.new("en", 0.0, cache_dir: dir, fetcher: slow_echo, retry_base: 0.0, jobs: 2)
        texts = ["文その1", "文その2", "文その3", "文その4", "文その5", "文その6"]
        results = tr.translate_batch(texts)
        results.should eq texts.map { |t| "[訳] #{t}" }
        max_in_flight.should eq 2
        tr.translated_count.should eq 6
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "translate_batch でレート制限に当たると、例外なく完了分だけ返る" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      calls = 0
      limited = ->(url : String) : String do
        calls += 1
        raise X5ch::Translate::RateLimitedError.new("429")
      end
      begin
        tr = X5ch::Translate::Translator.new("en", 0.0, cache_dir: dir, fetcher: limited, retry_base: 0.0, jobs: 2)
        results = tr.translate_batch(["文1", "文2", "文3", "文4"])
        results.should eq [nil, nil, nil, nil]
        tr.aborted?.should be_true
        calls.should be <= 2 # 同時実行中の分までで打ち止め
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "translate_batch で文が原因の失敗は、その件だけ \"\" になる" do
      dir = File.join(Dir.tempdir, "x5ch_translate_spec_#{Random.rand(1_000_000)}")
      picky = ->(url : String) : String do
        q = URI::Params.parse(URI.parse(url).query || "")["q"]
        raise X5ch::Translate::ContentError.new("400") if q.includes?("ダメ")
        fake_gtx_echo(url)
      end
      begin
        tr = X5ch::Translate::Translator.new("en", 0.0, cache_dir: dir, fetcher: picky, retry_base: 0.0, jobs: 2)
        results = tr.translate_batch(["良い文", "ダメな文", "別の良い文"])
        results[0].should eq "[訳] 良い文"
        results[1].should eq ""
        results[2].should eq "[訳] 別の良い文"
        tr.failed_count.should eq 1
        tr.aborted?.should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end

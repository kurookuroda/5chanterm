require "./spec_helper"

private class StubHistory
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

FIND_FIXTURE = <<-HTML
  <html><body>
  <a class="list_line_link" href="//mao.5ch.io/test/read.cgi/linux/1765829109/">
  <div class="list_line_link_title">テスト &amp; スレッド [862423712] (508)</div>
  </a>
  <a class="list_line_link" href="//egg.5ch.net/test/read.cgi/newsplus/1795000000/">
  <div class="list_line_link_title">注記なしスレ</div>
  </a>
  </body></html>
  HTML

FF5CH_FIXTURE = <<-HTML
  <html><body>
  <a href="https://mao.5ch.net/test/read.cgi/linux/1765829109/">テストスレ (123)</a>
  </body></html>
  HTML

describe X5ch::FivechBrowser do
  it "parses find results with unescape, note-stripping and count extraction" do
    results = X5ch::FivechBrowser.parse_search_results(FIND_FIXTURE, "find", StubHistory.new)
    results.size.should eq(2)
    results[0].title.should eq("テスト & スレッド")
    results[0].count.should eq(508)
    results[0].board_url.should eq("https://mao.5ch.io/linux/")
    results[0].dat_file.should eq("1765829109.dat")
    results[1].title.should eq("注記なしスレ")
    results[1].count.should eq(0)
  end

  it "parses ff5ch results" do
    results = X5ch::FivechBrowser.parse_search_results(FF5CH_FIXTURE, "ff5ch", StubHistory.new)
    results.size.should eq(1)
    results[0].title.should eq("テストスレ")
    results[0].count.should eq(123)
  end

  it "sorts results by new and count, stably" do
    results = [
      X5ch::FivechBrowser::ThreadInfo.new(dat_file: "1000000000.dat", title: "old", count: 10),
      X5ch::FivechBrowser::ThreadInfo.new(dat_file: "1795000000.dat", title: "new", count: 5),
      X5ch::FivechBrowser::ThreadInfo.new(dat_file: "1500000000.dat", title: "mid", count: 99),
    ]
    X5ch::FivechBrowser.sort_results(results, "new").map(&.title).should eq(["new", "mid", "old"])
    X5ch::FivechBrowser.sort_results(results, "count").map(&.title).should eq(["mid", "old", "new"])
    X5ch::FivechBrowser.sort_results(results, "asis").map(&.title).should eq(["old", "new", "mid"])
    expect_raises(X5ch::FivechBrowser::SearchError, "未知のソート方式: bogus") do
      X5ch::FivechBrowser.sort_results(results, "bogus")
    end
  end

  it "rejects unknown backends before fetching" do
    fetcher = X5ch::FivechBrowser::Fetcher.new("test-agent")
    expect_raises(X5ch::FivechBrowser::SearchError, "未知の検索バックエンド: bogus") do
      X5ch::FivechBrowser.search_global(fetcher, StubHistory.new, "keyword", "bogus")
    end
  end
end

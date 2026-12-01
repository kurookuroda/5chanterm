require "./spec_helper"
require "file_utils"

describe X5ch::Webhook do
  it "formats a post" do
    post = X5ch::FivechBrowser::Post.new(num: 42, name: "名無し", date: "2026/01/01", message: "本文")
    X5ch::Webhook.format_post(post).should eq("**42** : 名無し : 2026/01/01\n本文")
  end

  it "loads webhook urls from a JSON array file" do
    path = File.tempname("webhooks", ".json")
    File.write(path, %(["https://example.com/a", " https://example.com/b ", ""]))
    begin
      X5ch::Webhook.load_webhook_urls(path).should eq(["https://example.com/a", "https://example.com/b"])
    ensure
      File.delete(path)
    end
  end

  it "loads webhook urls from a line-based file with comments" do
    path = File.tempname("webhooks", ".txt")
    File.write(path, "# コメント\nhttps://example.com/a\n\nhttps://example.com/b\n")
    begin
      X5ch::Webhook.load_webhook_urls(path).should eq(["https://example.com/a", "https://example.com/b"])
    ensure
      File.delete(path)
    end
  end

  it "returns an empty list for a missing file" do
    X5ch::Webhook.load_webhook_urls("/nonexistent/webhooks.json").should be_empty
  end
end

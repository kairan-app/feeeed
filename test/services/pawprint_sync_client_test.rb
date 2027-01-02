require "test_helper"

class PawprintSyncClientTest < ActiveSupport::TestCase
  setup do
    @old_url = ENV["PAWPRINT_SYNC_URL"]
    @old_token = ENV["PAWPRINT_SYNC_TOKEN"]
    ENV["PAWPRINT_SYNC_URL"] = "https://sync.example.com/api/internal/sync/items"
    ENV["PAWPRINT_SYNC_TOKEN"] = "secret-sync-token"

    @user = create(:user, google_guid: "google-sub-123", email: "alice@example.com")
    @channel = create(:channel, feed_url: "https://blog.example.com/feed.xml", site_url: "https://blog.example.com")
    @item = create(
      :item,
      channel: @channel,
      title: "Sample Post",
      url: "https://blog.example.com/posts/1",
      image_url: "https://blog.example.com/og.png"
    )
    @pawprint = @user.pawprints.create!(item: @item, memo: "Great read")
  end

  teardown do
    ENV["PAWPRINT_SYNC_URL"] = @old_url
    ENV["PAWPRINT_SYNC_TOKEN"] = @old_token
  end

  test "enabled? requires both PAWPRINT_SYNC_URL and PAWPRINT_SYNC_TOKEN" do
    assert PawprintSyncClient.enabled?

    ENV["PAWPRINT_SYNC_TOKEN"] = ""
    assert_not PawprintSyncClient.enabled?

    ENV["PAWPRINT_SYNC_TOKEN"] = "token"
    ENV["PAWPRINT_SYNC_URL"] = nil
    assert_not PawprintSyncClient.enabled?
  end

  test "serialize maps pawprint, item, channel, and user fields" do
    payload = PawprintSyncClient.serialize(@pawprint)

    assert_equal "google-sub-123", payload[:google_sub]
    assert_equal "alice@example.com", payload[:email]
    assert_equal "https://blog.example.com/posts/1", payload[:item_url]
    assert_equal "Sample Post", payload[:title]
    assert_equal "https://blog.example.com", payload[:site_url]
    assert_equal "https://blog.example.com/feed.xml", payload[:feed_url]
    assert_equal "https://blog.example.com/og.png", payload[:image_url]
    assert_equal "Great read", payload[:comment]
    assert_equal @pawprint.created_at.utc.iso8601(3), payload[:created_at]
    assert_equal @pawprint.updated_at.utc.iso8601(3), payload[:updated_at]
  end

  test "serialize drops optional image_url over 2048 chars and returns nil for invalid item_url" do
    @item.update_column(:image_url, "https://blog.example.com/" + ("a" * 2048))
    payload = PawprintSyncClient.serialize(@pawprint.reload)
    assert_nil payload[:image_url]

    @item.update_column(:url, "http://exa mple.com/bad")
    assert_nil PawprintSyncClient.serialize(@pawprint.reload)
  end

  test "upsert_items posts JSON with bearer token and classifies error statuses" do
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post("/api/internal/sync/items") do |env|
        assert_equal "Bearer secret-sync-token", env.request_headers["Authorization"]
        assert_equal "application/json", env.request_headers["Content-Type"]
        body = JSON.parse(env.body)
        assert_equal 1, body["items"].size
        [ 200, { "Content-Type" => "application/json" }, { synced: 1, skipped: 0 }.to_json ]
      end
    end
    conn = Faraday.new { |f| f.adapter :test, stubs }
    PawprintSyncClient.stubs(:connection).returns(conn)

    result = PawprintSyncClient.upsert_items([ PawprintSyncClient.serialize(@pawprint) ])
    assert_equal({ "synced" => 1, "skipped" => 0 }, result)
    stubs.verify_stubbed_calls

    err_500 = Faraday.new { |f| f.adapter(:test) { |s| s.post("/api/internal/sync/items") { [ 503, {}, "unavailable" ] } } }
    PawprintSyncClient.stubs(:connection).returns(err_500)
    assert_raises(PawprintSyncClient::ServerError) do
      PawprintSyncClient.upsert_items([ PawprintSyncClient.serialize(@pawprint) ])
    end

    err_400 = Faraday.new { |f| f.adapter(:test) { |s| s.post("/api/internal/sync/items") { [ 400, {}, "bad request" ] } } }
    PawprintSyncClient.stubs(:connection).returns(err_400)
    assert_raises(PawprintSyncClient::ClientError) do
      PawprintSyncClient.upsert_items([ PawprintSyncClient.serialize(@pawprint) ])
    end
  end

  test "delete_item sends DELETE request with google_sub and item_url" do
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.delete("/api/internal/sync/items") do |env|
        assert_equal "Bearer secret-sync-token", env.request_headers["Authorization"]
        body = JSON.parse(env.body)
        assert_equal "google-sub-123", body["google_sub"]
        assert_equal "https://blog.example.com/posts/1", body["item_url"]
        [ 200, { "Content-Type" => "application/json" }, { deleted: 1 }.to_json ]
      end
    end
    conn = Faraday.new { |f| f.adapter :test, stubs }
    PawprintSyncClient.stubs(:connection).returns(conn)

    result = PawprintSyncClient.delete_item(google_sub: "google-sub-123", item_url: "https://blog.example.com/posts/1")
    assert_equal({ "deleted" => 1 }, result)
    stubs.verify_stubbed_calls
  end

  test "backfill deduplicates duplicate item_url per user and batches requests" do
    other_channel = create(:channel, feed_url: "https://other.example.com/feed.xml")
    dup_item = create(:item, channel: other_channel, url: @item.url, title: "Dup Title")
    older_time = 2.days.ago.change(usec: 0)
    @pawprint.update_columns(created_at: 1.day.ago.change(usec: 0), updated_at: 1.day.ago.change(usec: 0))
    dup_pawprint = @user.pawprints.create!(item: dup_item, memo: nil)
    dup_pawprint.update_columns(created_at: older_time, updated_at: older_time)

    second_item = create(:item, channel: @channel, url: "https://blog.example.com/posts/2")
    @user.pawprints.create!(item: second_item, memo: "Second")

    sent_batches = []
    PawprintSyncClient.stubs(:upsert_items).with do |batch|
      sent_batches << batch
      true
    end.returns({ "synced" => 1, "skipped" => 0 })

    stats = PawprintSyncClient.backfill(scope: @user.pawprints, batch_size: 1, io: nil)

    assert_equal 3, stats[:total_pawprints]
    assert_equal 2, stats[:unique_items]
    assert_equal 0, stats[:skipped_invalid]
    assert_equal 2, stats[:batches]
    assert_equal 2, sent_batches.size

    merged_first = sent_batches.flatten.find { |r| r[:item_url] == @item.url }
    assert_equal "Great read", merged_first[:comment]
    assert_equal older_time.utc.iso8601(3), merged_first[:created_at]
  end
end

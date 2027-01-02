require "test_helper"

class PawprintSyncJobTest < ActiveJob::TestCase
  setup do
    @original_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test

    @old_url = ENV["PAWPRINT_SYNC_URL"]
    @old_token = ENV["PAWPRINT_SYNC_TOKEN"]
    ENV["PAWPRINT_SYNC_URL"] = "https://sync.example.com/api/internal/sync/items"
    ENV["PAWPRINT_SYNC_TOKEN"] = "secret-sync-token"

    @user = create(:user, google_guid: "google-sub-456", email: "bob@example.com")
    @channel = create(:channel, feed_url: "https://example.com/feed.xml", site_url: "https://example.com")
    @item = create(:item, channel: @channel, url: "https://example.com/entry/1")
    clear_enqueued_jobs
  end

  teardown do
    ENV["PAWPRINT_SYNC_URL"] = @old_url
    ENV["PAWPRINT_SYNC_TOKEN"] = @old_token
    ActiveJob::Base.queue_adapter = @original_adapter
  end

  test "callbacks do not enqueue PawprintSyncJob when sync ENV is unset" do
    ENV["PAWPRINT_SYNC_URL"] = nil
    ENV["PAWPRINT_SYNC_TOKEN"] = nil

    assert_no_enqueued_jobs(only: PawprintSyncJob) do
      pawprint = @user.pawprints.create!(item: @item, memo: "hello")
      pawprint.update!(memo: "updated")
      pawprint.destroy!
    end
  end

  test "callbacks enqueue upsert on create and memo update, and delete on destroy" do
    pawprint = nil
    assert_enqueued_with(job: PawprintSyncJob) do
      pawprint = @user.pawprints.create!(item: @item, memo: "first")
    end
    clear_enqueued_jobs

    assert_enqueued_with(job: PawprintSyncJob, args: [ { action: "upsert", pawprint_id: pawprint.id } ]) do
      pawprint.update!(memo: "edited")
    end
    clear_enqueued_jobs

    assert_no_enqueued_jobs(only: PawprintSyncJob) do
      pawprint.touch
    end

    assert_enqueued_with(
      job: PawprintSyncJob,
      args: [ { action: "delete", user_id: @user.id, google_sub: "google-sub-456", item_url: "https://example.com/entry/1" } ]
    ) do
      pawprint.destroy!
    end
  end

  test "destroying user does not enqueue delete so that synced records remain" do
    @user.pawprints.create!(item: @item, memo: "bye")
    clear_enqueued_jobs

    assert_no_enqueued_jobs(only: PawprintSyncJob) do
      @user.destroy!
    end
  end

  test "destroying item still enqueues delete" do
    @user.pawprints.create!(item: @item, memo: "bye")
    clear_enqueued_jobs

    assert_enqueued_with(
      job: PawprintSyncJob,
      args: [ { action: "delete", user_id: @user.id, google_sub: "google-sub-456", item_url: "https://example.com/entry/1" } ]
    ) do
      @item.destroy!
    end
  end

  test "perform upsert sends serialized pawprint" do
    pawprint = @user.pawprints.create!(item: @item, memo: "memo")

    PawprintSyncClient.expects(:upsert_items).with do |items|
      items.size == 1 && items.first[:item_url] == @item.url && items.first[:comment] == "memo"
    end.once

    PawprintSyncJob.perform_now(action: "upsert", pawprint_id: pawprint.id)
  end

  test "perform upsert is a no-op when pawprint was already deleted" do
    PawprintSyncClient.expects(:upsert_items).never

    PawprintSyncJob.perform_now(action: "upsert", pawprint_id: -1)
  end

  test "perform delete calls delete_item when no other pawprint shares the item_url" do
    PawprintSyncClient.expects(:delete_item).with(google_sub: "google-sub-456", item_url: @item.url).once

    PawprintSyncJob.perform_now(
      action: "delete",
      user_id: @user.id,
      google_sub: "google-sub-456",
      item_url: @item.url
    )
  end

  test "perform delete upserts remaining pawprint instead of deleting when duplicate URL still exists" do
    other_channel = create(:channel, feed_url: "https://other.example.com/feed.xml")
    dup_item = create(:item, channel: other_channel, url: @item.url)
    remaining = @user.pawprints.create!(item: dup_item, memo: "still here")

    PawprintSyncClient.expects(:delete_item).never
    PawprintSyncClient.expects(:upsert_items).with do |items|
      items.size == 1 && items.first[:item_url] == remaining.item.url && items.first[:comment] == "still here"
    end.once

    PawprintSyncJob.perform_now(
      action: "delete",
      user_id: @user.id,
      google_sub: "google-sub-456",
      item_url: @item.url
    )
  end
end

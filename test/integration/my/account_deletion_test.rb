require "test_helper"

# rururu を退会しても、Kenbun に移した Pawprint の記録は残す。個別の削除は従来どおり伝える
class My::AccountDeletionTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @original_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test

    @old_url = ENV["PAWPRINT_SYNC_URL"]
    @old_token = ENV["PAWPRINT_SYNC_TOKEN"]
    ENV["PAWPRINT_SYNC_URL"] = "https://sync.example.com/api/internal/sync/items"
    ENV["PAWPRINT_SYNC_TOKEN"] = "secret-sync-token"

    @user = create(:user, google_guid: "google-sub-789")
    @item = create(:item, url: "https://example.com/entry/1")
    @other_item = create(:item, url: "https://example.com/entry/2")
    @user.pawprints.create!(item: @item, memo: "first")
    @user.pawprints.create!(item: @other_item, memo: "second")
    clear_enqueued_jobs

    sign_in(@user)
  end

  teardown do
    ENV["PAWPRINT_SYNC_URL"] = @old_url
    ENV["PAWPRINT_SYNC_TOKEN"] = @old_token
    ActiveJob::Base.queue_adapter = @original_adapter
  end

  test "退会すると Pawprint は消えるが、同期先には削除を伝えない" do
    PawprintSyncClient.expects(:delete_item).never

    perform_enqueued_jobs(only: PawprintSyncJob) do
      delete my_path
    end

    assert_redirected_to root_path
    assert_not User.exists?(@user.id)
    assert_equal 0, Pawprint.where(user_id: @user.id).count
    assert_performed_jobs 0, only: PawprintSyncJob
  end

  test "Pawprint を個別に消すと、その1件だけ同期先に削除を伝える" do
    PawprintSyncClient.expects(:delete_item).with(google_sub: "google-sub-789", item_url: @item.url).once

    perform_enqueued_jobs(only: PawprintSyncJob) do
      delete item_pawprint_path(@item), as: :turbo_stream
    end

    assert_response :success
    assert_equal [ @other_item.id ], @user.pawprints.pluck(:item_id)
  end

  test "個別に消した直後に退会しても、個別の削除は同期先に伝わる" do
    delete item_pawprint_path(@item), as: :turbo_stream
    delete my_path

    PawprintSyncClient.expects(:delete_item).with(google_sub: "google-sub-789", item_url: @item.url).once
    perform_enqueued_jobs(only: PawprintSyncJob)

    assert_performed_jobs 1, only: PawprintSyncJob
  end
end

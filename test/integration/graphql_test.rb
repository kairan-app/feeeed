require "test_helper"

class GraphqlTest < ActionDispatch::IntegrationTest
  setup do
    @user = create(:user)
    @channel = create(:channel)
    @user.subscribe(@channel)
    @plain, @app_password = AppPassword.issue!(user: @user, name: "MacBook")
  end

  def post_graphql(query, variables: nil, token: nil)
    headers = { "Content-Type" => "application/json" }
    headers["Authorization"] = "Bearer #{token}" if token

    payload = { query: query }
    payload[:variables] = variables if variables

    post "/graphql",
      params: payload.to_json,
      headers: headers
  end

  test "viewer returns nil when no Authorization header" do
    post_graphql("{ viewer { id } }")

    body = JSON.parse(response.body)
    assert_nil body.dig("data", "viewer")
  end

  test "viewer returns nil for invalid token" do
    post_graphql("{ viewer { id } }", token: "rururu_invalid")

    body = JSON.parse(response.body)
    assert_nil body.dig("data", "viewer")
  end

  test "viewer returns authenticated user" do
    post_graphql("{ viewer { id name email } }", token: @plain)

    body = JSON.parse(response.body)
    assert_equal @user.name, body.dig("data", "viewer", "name")
    assert_equal @user.email, body.dig("data", "viewer", "email")
  end

  test "viewer.subscriptions returns subscribed channels" do
    query = "{ viewer { subscriptions { channel { id title feedUrl } } } }"
    post_graphql(query, token: @plain)

    body = JSON.parse(response.body)
    channels = body.dig("data", "viewer", "subscriptions").map { |s| s["channel"] }
    assert_equal [ @channel.title ], channels.map { |c| c["title"] }
    assert_equal [ @channel.feed_url ], channels.map { |c| c["feedUrl"] }
  end

  test "revoked App Password does not authenticate" do
    @app_password.revoke!
    post_graphql("{ viewer { id } }", token: @plain)

    body = JSON.parse(response.body)
    assert_nil body.dig("data", "viewer")
  end

  test "App Password last_used_at is updated on successful auth" do
    assert_nil @app_password.last_used_at

    travel 1.minute do
      post_graphql("{ viewer { id } }", token: @plain)
    end

    assert_not_nil @app_password.reload.last_used_at
  end

  test "authenticated request creates an Ahoy event tied to the user" do
    assert_difference "Ahoy::Event.where(name: 'graphql#execute').count", 1 do
      post_graphql("query GetViewer { viewer { id name } }", token: @plain)
    end

    event = Ahoy::Event.where(name: "graphql#execute").last
    assert_equal @user.id, event.user_id
    assert_equal "GetViewer", event.properties["operation_name"]
    assert_equal [ "viewer" ], event.properties["root_fields"]
    assert_equal true, event.properties["authenticated"]
  end

  test "unauthenticated request creates an Ahoy event without a user" do
    assert_difference "Ahoy::Event.where(name: 'graphql#execute').count", 1 do
      post_graphql("{ viewer { id } }")
    end

    event = Ahoy::Event.where(name: "graphql#execute").last
    assert_nil event.user_id
    assert_equal false, event.properties["authenticated"]
    assert_equal [ "viewer" ], event.properties["root_fields"]
  end

  test "pawprints with scope MY returns only pawprints of the current user" do
    other = create(:user)
    item_a = create(:item, channel: @channel)
    item_b = create(:item, channel: @channel)
    @user.paw(item_a, memo: "mine")
    other.paw(item_b, memo: "theirs")

    query = "{ pawprints(scope: MY) { memo user { id } item { title } } }"
    post_graphql(query, token: @plain)

    body = JSON.parse(response.body)
    pps = body.dig("data", "pawprints")
    assert_equal [ "mine" ], pps.map { |p| p["memo"] }
    assert_equal [ @user.id.to_s ], pps.map { |p| p.dig("user", "id") }
  end

  test "pawprints orders by id desc and respects first" do
    items = Array.new(3) { create(:item, channel: @channel) }
    items.each { |i| @user.paw(i, memo: nil) }

    query = "{ pawprints(scope: MY, first: 2) { item { title } } }"
    post_graphql(query, token: @plain)

    body = JSON.parse(response.body)
    titles = body.dig("data", "pawprints").map { |p| p.dig("item", "title") }
    assert_equal [ items[2].title, items[1].title ], titles
  end

  test "pawprints supports keyset pagination via before" do
    items = Array.new(3) { create(:item, channel: @channel) }
    pps = items.map { |i| @user.paw(i, memo: nil) }
    middle_id = pps[1].id

    query = "{ pawprints(scope: MY, before: \"#{middle_id}\") { id } }"
    post_graphql(query, token: @plain)

    body = JSON.parse(response.body)
    ids = body.dig("data", "pawprints").map { |p| p["id"] }
    assert_equal [ pps[0].id.to_s ], ids
  end

  test "pawprints filters by since and until on created_at" do
    items = Array.new(3) { create(:item, channel: @channel) }
    pps = items.map { |i| @user.paw(i, memo: nil) }
    pps[0].update_column(:created_at, Time.zone.parse("2026-04-01 10:00:00"))
    pps[1].update_column(:created_at, Time.zone.parse("2026-04-05 10:00:00"))
    pps[2].update_column(:created_at, Time.zone.parse("2026-04-10 10:00:00"))

    query = '{ pawprints(scope: MY, since: "2026-04-03T00:00:00+09:00", until: "2026-04-08T00:00:00+09:00") { id } }'
    post_graphql(query, token: @plain)
    ids = JSON.parse(response.body).dig("data", "pawprints").map { |p| p["id"] }
    assert_equal [ pps[1].id.to_s ], ids

    query = '{ pawprints(scope: MY, since: "2026-04-05T10:00:00+09:00") { id } }'
    post_graphql(query, token: @plain)
    ids = JSON.parse(response.body).dig("data", "pawprints").map { |p| p["id"] }
    assert_equal [ pps[2].id.to_s, pps[1].id.to_s ], ids
  end

  test "pawprints with scope MY returns empty when unauthenticated" do
    @user.paw(create(:item, channel: @channel), memo: "x")

    post_graphql("{ pawprints(scope: MY) { id } }")

    body = JSON.parse(response.body)
    assert_equal [], body.dig("data", "pawprints")
  end

  test "unreadItems returns subscribed items not pawprinted/skipped" do
    fresh = create(:item, channel: @channel)
    pawed = create(:item, channel: @channel)
    @user.paw(pawed, memo: nil)
    skipped = create(:item, channel: @channel)
    ItemSkip.create!(user: @user, item: skipped)
    other_channel = create(:channel)
    create(:item, channel: other_channel)

    query = "{ unreadItems { id title channel { id } } }"
    post_graphql(query, token: @plain)

    body = JSON.parse(response.body)
    ids = body.dig("data", "unreadItems").map { |i| i["id"] }
    assert_equal [ fresh.id.to_s ], ids
  end

  test "unreadItems excludes items older than rangeDays" do
    recent = create(:item, channel: @channel)
    old = create(:item, channel: @channel)
    old.update_column(:created_at, 10.days.ago)

    query = "{ unreadItems(rangeDays: 3) { id } }"
    post_graphql(query, token: @plain)

    body = JSON.parse(response.body)
    ids = body.dig("data", "unreadItems").map { |i| i["id"] }
    assert_equal [ recent.id.to_s ], ids
  end

  test "unreadItems orders by id desc and supports before" do
    items = Array.new(3) { create(:item, channel: @channel) }

    query = "{ unreadItems(first: 2) { id } }"
    post_graphql(query, token: @plain)
    ids = JSON.parse(response.body).dig("data", "unreadItems").map { |i| i["id"] }
    assert_equal [ items[2].id.to_s, items[1].id.to_s ], ids

    query = "{ unreadItems(before: \"#{items[1].id}\") { id } }"
    post_graphql(query, token: @plain)
    ids = JSON.parse(response.body).dig("data", "unreadItems").map { |i| i["id"] }
    assert_equal [ items[0].id.to_s ], ids
  end

  test "unreadItems returns empty when unauthenticated" do
    create(:item, channel: @channel)

    post_graphql("{ unreadItems { id } }")

    body = JSON.parse(response.body)
    assert_equal [], body.dig("data", "unreadItems")
  end

  test "unreadItems with channelGroupId returns items only from groups the user can access" do
    own_group = create(:channel_group, owner: @user)
    own_group.channels << @channel
    item_in_own = create(:item, channel: @channel)

    other_user = create(:user)
    other_group = create(:channel_group, owner: other_user)
    other_channel = create(:channel)
    other_group.channels << other_channel
    create(:item, channel: other_channel)

    query = "{ unreadItems(channelGroupId: \"#{own_group.id}\") { id } }"
    post_graphql(query, token: @plain)
    ids = JSON.parse(response.body).dig("data", "unreadItems").map { |i| i["id"] }
    assert_equal [ item_in_own.id.to_s ], ids

    query = "{ unreadItems(channelGroupId: \"#{other_group.id}\") { id } }"
    post_graphql(query, token: @plain)
    ids = JSON.parse(response.body).dig("data", "unreadItems").map { |i| i["id"] }
    assert_equal [], ids, "他人所有のChannelGroupから記事が取れてはいけない"
  end

  CREATE_PAWPRINT_MUTATION = <<~GRAPHQL
    mutation CreatePawprint($input: CreatePawprintInput!) {
      createPawprint(input: $input) {
        pawprint {
          id
          memo
          createdAt
          item {
            id
            url
          }
        }
        errors
      }
    }
  GRAPHQL

  test "createPawprint returns top-level error when unauthenticated" do
    item = create(:item, channel: @channel, url: "https://example.com/unauth")

    assert_no_difference "Pawprint.count" do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: item.url, memo: "hello" } }
      )
    end

    body = JSON.parse(response.body)
    assert_nil body.dig("data", "createPawprint")
    assert_equal [ "Authentication required" ], body["errors"].map { |e| e["message"] }
  end

  test "createPawprint creates a pawprint by itemUrl with memo" do
    item = create(:item, channel: @channel, url: "https://example.com/post-1")

    assert_difference "Pawprint.count", 1 do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: item.url, memo: "Great article" } },
        token: @plain
      )
    end

    body = JSON.parse(response.body)
    payload = body.dig("data", "createPawprint")
    assert_equal [], payload["errors"]
    assert_equal "Great article", payload.dig("pawprint", "memo")
    assert_equal item.id.to_s, payload.dig("pawprint", "item", "id")
    assert_equal item.url, payload.dig("pawprint", "item", "url")
    assert_not_nil payload.dig("pawprint", "createdAt")
  end

  test "createPawprint creates a pawprint without memo" do
    item = create(:item, channel: @channel, url: "https://example.com/post-2")

    assert_difference "Pawprint.count", 1 do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: item.url } },
        token: @plain
      )
    end

    body = JSON.parse(response.body)
    payload = body.dig("data", "createPawprint")
    assert_equal [], payload["errors"]
    assert_nil payload.dig("pawprint", "memo")
    assert_nil @user.pawprints.find_by!(item: item).memo
  end

  test "createPawprint is idempotent and preserves existing memo when memo is omitted" do
    item = create(:item, channel: @channel, url: "https://example.com/post-3")
    existing = @user.paw(item, memo: "keep me")

    assert_no_difference "Pawprint.count" do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: item.url } },
        token: @plain
      )
    end

    body = JSON.parse(response.body)
    payload = body.dig("data", "createPawprint")
    assert_equal [], payload["errors"]
    assert_equal existing.id.to_s, payload.dig("pawprint", "id")
    assert_equal "keep me", payload.dig("pawprint", "memo")
    assert_equal "keep me", existing.reload.memo
  end

  test "createPawprint updates and clears memo when memo is specified on existing pawprint" do
    item = create(:item, channel: @channel, url: "https://example.com/post-4")
    existing = @user.paw(item, memo: "initial")

    assert_no_difference "Pawprint.count" do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: item.url, memo: "updated" } },
        token: @plain
      )
    end

    payload = JSON.parse(response.body).dig("data", "createPawprint")
    assert_equal [], payload["errors"]
    assert_equal "updated", payload.dig("pawprint", "memo")
    assert_equal "updated", existing.reload.memo

    assert_no_difference "Pawprint.count" do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: item.url, memo: "" } },
        token: @plain
      )
    end

    payload = JSON.parse(response.body).dig("data", "createPawprint")
    assert_equal [], payload["errors"]
    assert_nil payload.dig("pawprint", "memo")
    assert_nil existing.reload.memo
  end

  test "createPawprint returns validation error when memo exceeds 300 characters" do
    item = create(:item, channel: @channel, url: "https://example.com/post-5")

    assert_no_difference "Pawprint.count" do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: item.url, memo: "a" * 301 } },
        token: @plain
      )
    end

    payload = JSON.parse(response.body).dig("data", "createPawprint")
    assert_nil payload["pawprint"]
    assert_not_empty payload["errors"]
  end

  test "createPawprint returns error when itemUrl is not found" do
    assert_no_difference "Pawprint.count" do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: "https://example.com/does-not-exist" } },
        token: @plain
      )
    end

    payload = JSON.parse(response.body).dig("data", "createPawprint")
    assert_nil payload["pawprint"]
    assert_equal [ "Item not found" ], payload["errors"]
  end

  test "createPawprint returns error when itemUrl is blank" do
    assert_no_difference "Pawprint.count" do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: "   " } },
        token: @plain
      )
    end

    payload = JSON.parse(response.body).dig("data", "createPawprint")
    assert_nil payload["pawprint"]
    assert_equal [ "itemUrl can't be blank" ], payload["errors"]
  end

  test "createPawprint matches percent-encoded multibyte item URLs" do
    item = create(:item, channel: @channel, url: "https://example.com/%E6%97%A5%E6%9C%AC%E8%AA%9E")

    assert_difference "Pawprint.count", 1 do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: "https://example.com/日本語", memo: "decoded input" } },
        token: @plain
      )
    end

    payload = JSON.parse(response.body).dig("data", "createPawprint")
    assert_equal [], payload["errors"]
    assert_equal item.id.to_s, payload.dig("pawprint", "item", "id")
    assert_equal "decoded input", payload.dig("pawprint", "memo")
  end

  test "createPawprint resolves duplicate URLs by pawprint, then subscription, then latest id" do
    shared_url = "https://example.com/shared"
    second_subscribed_channel = create(:channel)
    @user.subscribe(second_subscribed_channel)
    unsubscribed_channel = create(:channel)

    subscribed_item = create(:item, channel: @channel, url: shared_url)
    unsubscribed_newer_item = create(:item, channel: unsubscribed_channel, url: shared_url)

    # 1. Prefers subscribed channel's item over newer unsubscribed channel's item
    post_graphql(
      CREATE_PAWPRINT_MUTATION,
      variables: { input: { itemUrl: shared_url, memo: "from sub" } },
      token: @plain
    )
    payload = JSON.parse(response.body).dig("data", "createPawprint")
    assert_equal subscribed_item.id.to_s, payload.dig("pawprint", "item", "id")

    # 2. Prefers already-pawprinted item over an even newer subscribed channel's item
    newer_subscribed_item = create(:item, channel: second_subscribed_channel, url: shared_url)
    assert_no_difference "Pawprint.count" do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: shared_url } },
        token: @plain
      )
    end
    payload = JSON.parse(response.body).dig("data", "createPawprint")
    assert_equal subscribed_item.id.to_s, payload.dig("pawprint", "item", "id")
    assert_equal "from sub", payload.dig("pawprint", "memo")
    assert_not_equal newer_subscribed_item.id, subscribed_item.id

    # 3. Falls back to latest id DESC when user subscribes to none of the matching channels
    other_user = create(:user)
    other_plain, = AppPassword.issue!(user: other_user, name: "CLI")
    post_graphql(
      CREATE_PAWPRINT_MUTATION,
      variables: { input: { itemUrl: shared_url } },
      token: other_plain
    )
    payload = JSON.parse(response.body).dig("data", "createPawprint")
    assert_equal newer_subscribed_item.id.to_s, payload.dig("pawprint", "item", "id")
    assert_operator newer_subscribed_item.id, :>, unsubscribed_newer_item.id
  end

  test "createPawprint records an Ahoy event" do
    item = create(:item, channel: @channel, url: "https://example.com/ahoy")

    assert_difference "Ahoy::Event.where(name: 'graphql#execute').count", 1 do
      post_graphql(
        CREATE_PAWPRINT_MUTATION,
        variables: { input: { itemUrl: item.url } },
        token: @plain
      )
    end

    event = Ahoy::Event.where(name: "graphql#execute").last
    assert_equal @user.id, event.user_id
    assert_equal "CreatePawprint", event.properties["operation_name"]
    assert_equal [ "createPawprint" ], event.properties["root_fields"]
    assert_equal true, event.properties["authenticated"]
  end

  REQUEST_CHANNEL_FETCH_MUTATION = <<~GRAPHQL
    mutation RequestChannelFetch($input: RequestChannelFetchInput!) {
      requestChannelFetch(input: $input) {
        channel {
          id
          title
          feedUrl
          lastItemsCheckedAt
        }
        enqueued
        errors
      }
    }
  GRAPHQL

  describe "requestChannelFetch" do
    setup do
      @original_queue_adapter = ActiveJob::Base.queue_adapter
      ActiveJob::Base.queue_adapter = :test
      clear_enqueued_jobs
    end

    teardown do
      ActiveJob::Base.queue_adapter = @original_queue_adapter
    end

    test "requestChannelFetch returns top-level error when unauthenticated" do
      assert_no_enqueued_jobs(only: ChannelItemsUpdaterJob) do
        post_graphql(
          REQUEST_CHANNEL_FETCH_MUTATION,
          variables: { input: { feedUrl: @channel.feed_url } }
        )
      end

      body = JSON.parse(response.body)
      assert_nil body.dig("data", "requestChannelFetch")
      assert_equal [ "Authentication required" ], body["errors"].map { |e| e["message"] }
    end

    test "requestChannelFetch enqueues fetch job by feedUrl" do
      checked_at = Time.zone.parse("2026-12-04 12:00:00")
      @channel.update_column(:last_items_checked_at, checked_at)

      assert_enqueued_with(job: ChannelItemsUpdaterJob, args: [ { channel_id: @channel.id } ]) do
        post_graphql(
          REQUEST_CHANNEL_FETCH_MUTATION,
          variables: { input: { feedUrl: "  #{@channel.feed_url}  " } },
          token: @plain
        )
      end

      payload = JSON.parse(response.body).dig("data", "requestChannelFetch")
      assert_equal true, payload["enqueued"]
      assert_equal [], payload["errors"]
      assert_equal @channel.id.to_s, payload.dig("channel", "id")
      assert_equal @channel.title, payload.dig("channel", "title")
      assert_equal @channel.feed_url, payload.dig("channel", "feedUrl")
      assert_equal checked_at.iso8601, payload.dig("channel", "lastItemsCheckedAt")
    end

    test "requestChannelFetch enqueues fetch job by channelId" do
      assert_enqueued_with(job: ChannelItemsUpdaterJob, args: [ { channel_id: @channel.id } ]) do
        post_graphql(
          REQUEST_CHANNEL_FETCH_MUTATION,
          variables: { input: { channelId: @channel.id.to_s } },
          token: @plain
        )
      end

      payload = JSON.parse(response.body).dig("data", "requestChannelFetch")
      assert_equal true, payload["enqueued"]
      assert_equal [], payload["errors"]
      assert_equal @channel.id.to_s, payload.dig("channel", "id")
    end

    test "requestChannelFetch succeeds when channelId and feedUrl match, and rejects mismatch" do
      other_channel = create(:channel, feed_url: "https://example.com/other-feed.xml")

      assert_enqueued_with(job: ChannelItemsUpdaterJob, args: [ { channel_id: @channel.id } ]) do
        post_graphql(
          REQUEST_CHANNEL_FETCH_MUTATION,
          variables: { input: { channelId: @channel.id.to_s, feedUrl: @channel.feed_url } },
          token: @plain
        )
      end

      payload = JSON.parse(response.body).dig("data", "requestChannelFetch")
      assert_equal true, payload["enqueued"]
      assert_equal [], payload["errors"]

      assert_no_enqueued_jobs(only: ChannelItemsUpdaterJob) do
        post_graphql(
          REQUEST_CHANNEL_FETCH_MUTATION,
          variables: { input: { channelId: @channel.id.to_s, feedUrl: other_channel.feed_url } },
          token: @plain
        )
      end

      payload = JSON.parse(response.body).dig("data", "requestChannelFetch")
      assert_equal false, payload["enqueued"]
      assert_nil payload["channel"]
      assert_equal [ "Channel not found" ], payload["errors"]
    end

    test "requestChannelFetch returns error when neither channelId nor feedUrl is given" do
      [ {}, { channelId: "  ", feedUrl: "  " } ].each do |input|
        assert_no_enqueued_jobs(only: ChannelItemsUpdaterJob) do
          post_graphql(
            REQUEST_CHANNEL_FETCH_MUTATION,
            variables: { input: input },
            token: @plain
          )
        end

        payload = JSON.parse(response.body).dig("data", "requestChannelFetch")
        assert_equal false, payload["enqueued"]
        assert_nil payload["channel"]
        assert_equal [ "channelId or feedUrl is required" ], payload["errors"]
      end
    end

    test "requestChannelFetch returns Channel not found for unknown feedUrl or invalid channelId" do
      [
        { feedUrl: "https://example.com/missing.xml" },
        { channelId: "99999999" },
        { channelId: "not-an-id" }
      ].each do |input|
        assert_no_enqueued_jobs(only: ChannelItemsUpdaterJob) do
          post_graphql(
            REQUEST_CHANNEL_FETCH_MUTATION,
            variables: { input: input },
            token: @plain
          )
        end

        payload = JSON.parse(response.body).dig("data", "requestChannelFetch")
        assert_equal false, payload["enqueued"]
        assert_nil payload["channel"]
        assert_equal [ "Channel not found" ], payload["errors"]
      end
    end

    test "requestChannelFetch does not enqueue stopped channels" do
      stopped_channel = create(:channel, feed_url: "https://example.com/stopped.xml")
      ChannelStopper.create!(channel: stopped_channel, reason: "Stopped")

      assert_no_enqueued_jobs(only: ChannelItemsUpdaterJob) do
        post_graphql(
          REQUEST_CHANNEL_FETCH_MUTATION,
          variables: { input: { feedUrl: stopped_channel.feed_url } },
          token: @plain
        )
      end

      payload = JSON.parse(response.body).dig("data", "requestChannelFetch")
      assert_equal false, payload["enqueued"]
      assert_nil payload["channel"]
      assert_equal [ "Channel is stopped" ], payload["errors"]
    end

    test "requestChannelFetch records an Ahoy event" do
      assert_difference "Ahoy::Event.where(name: 'graphql#execute').count", 1 do
        post_graphql(
          REQUEST_CHANNEL_FETCH_MUTATION,
          variables: { input: { feedUrl: @channel.feed_url } },
          token: @plain
        )
      end

      event = Ahoy::Event.where(name: "graphql#execute").last
      assert_equal @user.id, event.user_id
      assert_equal "RequestChannelFetch", event.properties["operation_name"]
      assert_equal [ "requestChannelFetch" ], event.properties["root_fields"]
      assert_equal true, event.properties["authenticated"]
    end
  end
end

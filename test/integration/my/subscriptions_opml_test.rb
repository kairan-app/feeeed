require "test_helper"

class My::SubscriptionsOpmlTest < ActionDispatch::IntegrationTest
  setup do
    @user = create(:user, name: "bob")
  end

  test "login is required" do
    get my_subscriptions_opml_path
    assert_response :redirect
  end

  test "downloads OPML containing only the signed-in user's subscriptions" do
    other_user = create(:user)
    my_channel = create(:channel, title: "My Feed", feed_url: "https://example.com/mine.xml")
    other_channel = create(:channel, title: "Other Feed", feed_url: "https://example.com/other.xml")

    @user.subscribe(my_channel)
    other_user.subscribe(other_channel)

    sign_in(@user)
    get my_subscriptions_opml_path

    assert_response :success
    assert_match %r{\Atext/x-opml}, response.media_type
    assert_match(/attachment; filename="rururu-subscriptions-\d{8}\.opml"/, response.headers["Content-Disposition"])

    doc = Nokogiri::XML(response.body) { |config| config.strict }
    urls = doc.xpath("//outline[@xmlUrl]/@xmlUrl").map(&:value)
    assert_equal [ "https://example.com/mine.xml" ], urls
  end

  test "subscriptions page shows Export OPML link with turbo disabled when subscriptions exist" do
    channel = create(:channel, title: "Example Feed", feed_url: "https://example.com/feed.xml")
    @user.subscribe(channel)

    sign_in(@user)
    get my_subscriptions_path

    assert_response :success
    assert_select "a[href='#{my_subscriptions_opml_path}'][data-turbo='false']", text: /Export OPML/
  end

  test "subscriptions page omits Export OPML link when user has no subscriptions" do
    sign_in(@user)
    get my_subscriptions_path

    assert_response :success
    assert_select "a[href='#{my_subscriptions_opml_path}']", count: 0
  end
end

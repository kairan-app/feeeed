require "test_helper"

class OpmlExporterTest < ActiveSupport::TestCase
  test "exports valid OPML 2.0 with head metadata" do
    user = create(:user, name: "alice")
    xml = OpmlExporter.export(user)
    doc = Nokogiri::XML(xml) { |config| config.strict }

    assert_equal "UTF-8", doc.encoding
    assert_equal "2.0", doc.at_xpath("/opml")["version"]
    assert_equal "rururu Subscriptions (@alice)", doc.at_xpath("/opml/head/title").text
    assert_nothing_raised { Time.rfc2822(doc.at_xpath("/opml/head/dateCreated").text) }
  end

  test "groups tagged subscriptions in tag position order, omits empty tags, and places untagged at top level" do
    user = create(:user)
    tag_news = user.subscription_tags.create!(name: "News")
    tag_empty = user.subscription_tags.create!(name: "Empty")
    tag_tech = user.subscription_tags.create!(name: "Tech")
    tag_tech.move_up # Move Tech before Empty; News=0, Tech=1, Empty=2

    ch_news = create(:channel, title: "Daily News", feed_url: "https://example.com/news.xml")
    ch_both_older = create(:channel, title: "Tech & News Old", feed_url: "https://example.com/both-old.xml")
    ch_both_newer = create(:channel, title: "Tech & News New", feed_url: "https://example.com/both-new.xml")
    ch_untagged = create(:channel, title: "Personal Blog", feed_url: "https://example.com/blog.xml")

    sub_news = Subscription.create!(user: user, channel: ch_news, created_at: 3.days.ago)
    sub_both_older = Subscription.create!(user: user, channel: ch_both_older, created_at: 2.days.ago)
    sub_both_newer = Subscription.create!(user: user, channel: ch_both_newer, created_at: 1.day.ago)
    Subscription.create!(user: user, channel: ch_untagged, created_at: 4.days.ago)

    sub_news.subscription_tags << tag_news
    sub_both_older.subscription_tags << [ tag_news, tag_tech ]
    sub_both_newer.subscription_tags << [ tag_news, tag_tech ]

    xml = OpmlExporter.export(user)
    doc = Nokogiri::XML(xml) { |config| config.strict }

    top_outlines = doc.xpath("/opml/body/outline")
    assert_equal 3, top_outlines.size

    # Tag folders ordered by position (News, then Tech), Empty omitted
    assert_equal "News", top_outlines[0]["text"]
    assert_equal "News", top_outlines[0]["title"]
    assert_nil top_outlines[0]["xmlUrl"]

    assert_equal "Tech", top_outlines[1]["text"]
    assert_equal "Tech", top_outlines[1]["title"]
    assert_nil top_outlines[1]["xmlUrl"]

    assert_nil doc.at_xpath("/opml/body/outline[@text='#{tag_empty.name}']")

    # Within each folder, ordered by subscription created_at DESC, id DESC
    assert_equal [ "Tech & News New", "Tech & News Old", "Daily News" ],
      top_outlines[0].xpath("./outline").map { |node| node["title"] }
    assert_equal [ "Tech & News New", "Tech & News Old" ],
      top_outlines[1].xpath("./outline").map { |node| node["title"] }

    # Untagged subscription appears directly under <body> after folders
    assert_equal "Personal Blog", top_outlines[2]["title"]
    assert_equal "https://example.com/blog.xml", top_outlines[2]["xmlUrl"]
  end

  test "includes optional attributes only when present" do
    user = create(:user)
    ch_full = create(
      :channel,
      title: "Full Channel",
      feed_url: "https://example.com/full.xml",
      site_url: "https://example.com",
      description: "Full description"
    )
    ch_minimal = create(
      :channel,
      title: "Minimal Channel",
      feed_url: "https://example.com/minimal.xml",
      site_url: nil,
      description: ""
    )

    user.subscribe(ch_full)
    user.subscribe(ch_minimal)

    xml = OpmlExporter.export(user)
    doc = Nokogiri::XML(xml) { |config| config.strict }

    full_node = doc.at_xpath("//outline[@xmlUrl='https://example.com/full.xml']")
    assert_equal "rss", full_node["type"]
    assert_equal "Full Channel", full_node["text"]
    assert_equal "Full Channel", full_node["title"]
    assert_equal "https://example.com", full_node["htmlUrl"]
    assert_equal "Full description", full_node["description"]

    minimal_node = doc.at_xpath("//outline[@xmlUrl='https://example.com/minimal.xml']")
    assert_equal "rss", minimal_node["type"]
    assert_equal "Minimal Channel", minimal_node["text"]
    assert_equal "Minimal Channel", minimal_node["title"]
    assert_nil minimal_node["htmlUrl"]
    assert_nil minimal_node["description"]
  end

  test "escapes XML special characters, strips illegal control characters, and preserves UTF-8" do
    user = create(:user, name: "user&<1>")
    user.stubs(:name).returns("user&<1>\x00")
    channel = create(
      :channel,
      title: "Foo & <Bar> \"Baz\"\x0B\x1F 日本語🎉",
      feed_url: "https://example.com/feed.xml?a=1&b=2",
      site_url: "https://example.com/?x=1&y=2",
      description: "Line1\x08\x0C & Line2 <tag>"
    )
    user.subscribe(channel)

    xml = OpmlExporter.export(user)
    doc = Nokogiri::XML(xml) { |config| config.strict }

    assert_equal "rururu Subscriptions (@user&<1>)", doc.at_xpath("/opml/head/title").text

    node = doc.at_xpath("//outline[@type='rss']")
    assert_equal "Foo & <Bar> \"Baz\" 日本語🎉", node["title"]
    assert_equal "Foo & <Bar> \"Baz\" 日本語🎉", node["text"]
    assert_equal "https://example.com/feed.xml?a=1&b=2", node["xmlUrl"]
    assert_equal "https://example.com/?x=1&y=2", node["htmlUrl"]
    assert_equal "Line1 & Line2 <tag>", node["description"]
  end

  test "strips Unicode noncharacters that are invalid in XML 1.0" do
    user = create(:user)
    user.subscribe(create(:channel, title: "A\u{FFFE}B\u{FFFF}C", feed_url: "https://example.com/feed.xml"))

    doc = Nokogiri::XML(OpmlExporter.export(user)) { |config| config.strict }

    assert_equal "ABC", doc.at_xpath("//outline[@type='rss']")["title"]
  end

  test "keeps a subscription tagged only with another user's tag, without exposing that tag" do
    user = create(:user)
    other_tag = create(:user).subscription_tags.create!(name: "Other's Tag")
    channel = create(:channel, feed_url: "https://example.com/feed.xml")
    subscription = Subscription.create!(user: user, channel: channel)
    subscription.subscription_tags << other_tag

    xml = OpmlExporter.export(user)
    doc = Nokogiri::XML(xml) { |config| config.strict }

    assert_equal [ "https://example.com/feed.xml" ], doc.xpath("/opml/body/outline/@xmlUrl").map(&:value)
    assert_not_includes xml, other_tag.name
  end

  test "produces valid OPML with empty body when user has no subscriptions" do
    user = create(:user)
    xml = OpmlExporter.export(user)
    doc = Nokogiri::XML(xml) { |config| config.strict }

    body = doc.at_xpath("/opml/body")
    assert_not_nil body
    assert_empty body.xpath("./outline")
  end

  test "round-trips cleanly with FeedUrlExtractor.extract_from_opml" do
    user = create(:user)
    tag_a = user.subscription_tags.create!(name: "Alpha")
    tag_b = user.subscription_tags.create!(name: "Beta")

    ch1 = create(:channel, feed_url: "https://example.com/1.xml")
    ch2 = create(:channel, feed_url: "https://example.com/2.xml")
    ch3 = create(:channel, feed_url: "https://example.com/3.xml")

    sub1 = Subscription.create!(user: user, channel: ch1)
    sub2 = Subscription.create!(user: user, channel: ch2)
    Subscription.create!(user: user, channel: ch3)

    sub1.subscription_tags << tag_a
    sub2.subscription_tags << [ tag_a, tag_b ]

    xml = OpmlExporter.export(user)
    extracted_urls = FeedUrlExtractor.extract_from_opml(StringIO.new(xml))

    assert_equal [
      "https://example.com/1.xml",
      "https://example.com/2.xml",
      "https://example.com/3.xml"
    ].sort, extracted_urls.sort
  end
end

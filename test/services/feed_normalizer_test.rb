require "test_helper"

class FeedNormalizerTest < ActiveSupport::TestCase
  test "applies pre-parse filters to fix Atom namespace" do
    xml_with_https = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <feed xmlns="https://www.w3.org/2005/Atom">
        <title>Test Feed</title>
        <link href="http://example.com" />
        <entry>
          <title>Test Entry</title>
          <link href="http://example.com/post/1" />
        </entry>
      </feed>
    XML

    result = FeedNormalizer.normalize_and_parse(xml_with_https, "http://example.com/feed.xml")

    assert_not_nil result[:feed]
    assert_includes result[:applied_filters], "AtomNamespaceFixer"
    assert_equal "Atom namespace URL protocol", result[:filter_details]["AtomNamespaceFixer"][:fixed]
  end

  test "applies post-parse filters to resolve relative URLs" do
    xml_with_relative_urls = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Test Feed</title>
          <link>/</link>
          <item>
            <title>Test Item</title>
            <link>/post/1</link>
          </item>
          <item>
            <title>Another Item</title>
            <link>/post/2</link>
          </item>
        </channel>
      </rss>
    XML

    result = FeedNormalizer.normalize_and_parse(xml_with_relative_urls, "http://example.com/feed.xml")

    assert_not_nil result[:feed]
    assert_equal "http://example.com/", result[:feed].url
    assert_equal "http://example.com/post/1", result[:feed].entries[0].url
    assert_equal "http://example.com/post/2", result[:feed].entries[1].url

    assert_includes result[:applied_filters], "RelativeUrlResolver"
    assert_equal 3, result[:filter_details]["RelativeUrlResolver"][:converted_count]
  end

  test "applies multiple filters when needed" do
    # XMLにAtom名前空間の問題と相対URLの両方がある
    xml_with_multiple_issues = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <feed xmlns="https://www.w3.org/2005/Atom">
        <title>Test Feed</title>
        <link href="/" />
        <entry>
          <title>Test Entry</title>
          <link href="/post/1" />
        </entry>
      </feed>
    XML

    result = FeedNormalizer.normalize_and_parse(xml_with_multiple_issues, "http://example.com/feed.xml")

    assert_not_nil result[:feed]
    assert_equal "http://example.com/", result[:feed].url
    assert_equal "http://example.com/post/1", result[:feed].entries[0].url

    assert_includes result[:applied_filters], "AtomNamespaceFixer"
    assert_includes result[:applied_filters], "RelativeUrlResolver"
    assert_equal 2, result[:applied_filters].size
  end

  test "handles well-formed feed without applying unnecessary filters" do
    xml_wellformed = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Test Feed</title>
          <link>http://example.com</link>
          <item>
            <title>Test Item</title>
            <link>http://example.com/post/1</link>
          </item>
        </channel>
      </rss>
    XML

    result = FeedNormalizer.normalize_and_parse(xml_wellformed, "http://example.com/feed.xml")

    assert_not_nil result[:feed]
    assert_empty result[:applied_filters]
    assert_empty result[:filter_details]
  end

  # FEEEED-8Z: HTTPレスポンスがBINARYエンコーディングで返ってくるとpre-parseフィルタで
  # Encoding::CompatibilityError: incompatible character encodings: UTF-8 and BINARY が発生する
  test "BINARY (ASCII-8BIT) エンコーディングの入力でもパースできる" do
    # pre-parseフィルタが発火するケース（copyrightタグにHTMLエンティティ）
    xml = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Test Feed</title>
          <link>http://example.com</link>
          <copyright>&copy; 2024 Example</copyright>
          <item>
            <title>Test Item</title>
            <link>http://example.com/post/1</link>
          </item>
        </channel>
      </rss>
    XML

    # HTTPレスポンスのようにBINARYエンコーディングにする
    binary_xml = xml.dup.force_encoding("ASCII-8BIT")
    assert_equal Encoding::ASCII_8BIT, binary_xml.encoding

    result = FeedNormalizer.normalize_and_parse(binary_xml, "http://example.com/feed.xml")

    assert_not_nil result[:feed]
    assert_equal "Test Feed", result[:feed].title
  end

  test "日本語を含むBINARYエンコーディングの入力でもパースできる" do
    xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<rss version=\"2.0\">\n<channel>\n<title>テストフィード</title>\n<link>http://example.com</link>\n<item>\n<title>テスト記事</title>\n<link>http://example.com/post/1</link>\n</item>\n</channel>\n</rss>"

    binary_xml = xml.encode("UTF-8").force_encoding("ASCII-8BIT")
    assert_equal Encoding::ASCII_8BIT, binary_xml.encoding

    result = FeedNormalizer.normalize_and_parse(binary_xml, "http://example.com/feed.xml")

    assert_not_nil result[:feed]
    assert_equal "テストフィード", result[:feed].title
  end

  test "raises error for invalid XML that cannot be parsed" do
    invalid_xml = "This is not valid XML at all"

    assert_raises(Feedjira::NoParserAvailable) do
      FeedNormalizer.normalize_and_parse(invalid_xml, "http://example.com/feed.xml")
    end
  end

  test "preserves feed content while applying filters" do
    xml = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <feed xmlns="https://www.w3.org/2005/Atom">
        <title>My Blog</title>
        <link href="/blog" />
        <entry>
          <title>First Post</title>
          <link href="/blog/first-post" />
          <summary>This is my first post</summary>
        </entry>
      </feed>
    XML

    result = FeedNormalizer.normalize_and_parse(xml, "http://myblog.com/atom.xml")

    feed = result[:feed]
    assert_equal "My Blog", feed.title
    assert_equal "http://myblog.com/blog", feed.url
    assert_equal 1, feed.entries.size
    assert_equal "First Post", feed.entries[0].title
    assert_equal "http://myblog.com/blog/first-post", feed.entries[0].url
    assert_equal "This is my first post", feed.entries[0].summary
  end

  test "壊れたところを直して、すべての entry を読めるようにする" do
    xml = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Broken Feed</title>
          <link>https://example.com/</link>
          <item><title>one&nbsp;1</title><link>https://example.com/1</link><guid>1</guid><pubDate>金, 25 9月 2026 16:07:00 GMT</pubDate></item>
          <item><title>two</title><link>https://example.com/2?a=1&b=2</link><guid>2</guid><pubDate>Wed, 24 Sep 2026 00:00:00 +0000</pubDate></item>
          <item><title>three\u0008</title><link>https://example.com/3</link><guid>3</guid><pubDate>Wed, 24 Sep 2026 00:00:00 +0000</pubDate></item>
          <item><title>four</title><link>https://example.com/4</link><guid>4</guid><pubDate>Wed, 24 Sep 2026 00:00:00 +0000</pubDate></item>
        </channel>
      </rss>
    XML

    result = FeedNormalizer.normalize_and_parse(xml, "https://example.com/feed.xml")

    assert_equal %w[1 2 3 4], result[:feed].entries.map(&:entry_id)
    assert_equal "one 1", result[:feed].entries[0].title
    assert_equal "https://example.com/2?a=1&b=2", result[:feed].entries[1].url
    assert_equal Time.utc(2026, 9, 25, 16, 7, 0), result[:feed].entries[0].published
    assert_equal %w[InvalidXmlCharRemover HtmlEntityFixer BareAmpersandEscaper LocalizedDateFixer],
                 result[:applied_filters]
  end

  test "フィルタが例外を出しても、そのフィルタを飛ばして読み進める" do
    FeedFilters::PreParse::HtmlEntityFixer.any_instance.stubs(:apply).raises(RuntimeError, "boom")
    Sentry.expects(:capture_exception).once
    xml = %(<?xml version="1.0"?><rss version="2.0"><channel><title>t&amp;u</title><link>https://example.com/</link></channel></rss>)

    result = FeedNormalizer.normalize_and_parse(xml, "https://example.com/feed.xml")

    assert_equal "t&u", result[:feed].title
    assert_not_includes result[:applied_filters], "HtmlEntityFixer"
  end

  test "post-parseフィルタが例外を出しても、そのフィルタを飛ばして読み進める" do
    FeedFilters::PostParse::RelativeUrlResolver.any_instance.stubs(:apply).raises(RuntimeError, "boom")
    Sentry.expects(:capture_exception).once
    xml = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0">
        <channel>
          <title>Test Feed</title>
          <link>https://example.com/</link>
          <item><title>Item</title><link>/post/1</link><guid>1</guid></item>
        </channel>
      </rss>
    XML

    result = FeedNormalizer.normalize_and_parse(xml, "https://example.com/feed.xml")

    assert_equal 1, result[:feed].entries.size
    assert_not_includes result[:applied_filters], "RelativeUrlResolver"
  end

  test "JSON Feed の本文には pre-parse フィルタを適用しない" do
    json = <<~JSON
      {"version":"https://jsonfeed.org/version/1.1","title":"t","items":[{"id":"https://e.com/p?a=1&b=2","url":"https://e.com/p?a=1&b=2","title":"A & B &nbsp;","date_published":"2026-09-24T00:00:00Z"}]}
    JSON

    result = FeedNormalizer.normalize_and_parse(json, "https://e.com/feed.json")

    entry = result[:feed].entries.first
    assert_equal "https://e.com/p?a=1&b=2", entry.entry_id
    assert_equal "https://e.com/p?a=1&b=2", entry.url
    assert_equal "A & B &nbsp;", entry.title
    assert_empty result[:applied_filters]
  end

  test "先頭に BOM と空白があっても XML なら pre-parse フィルタを適用する" do
    xml = "﻿ \n<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>t</title>" \
          "<link>https://example.com/</link><copyright>&copy; 2026</copyright></channel></rss>"

    result = FeedNormalizer.normalize_and_parse(xml, "https://example.com/feed.xml")

    assert_includes result[:applied_filters], "HtmlEntityFixer"
  end

  test "UTF-8 と自称しつつ不正なバイト列を含む本文でも、不正なバイト列を除いてパースする (#929)" do
    xml = "<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>t\xFF</title>" \
          "<link>https://example.com/</link><item><title>記事\xFE</title><link>https://example.com/p/1</link></item>" \
          "</channel></rss>".dup.force_encoding("UTF-8")
    assert_not xml.valid_encoding?

    Sentry.expects(:capture_exception).never

    result = FeedNormalizer.normalize_and_parse(xml, "https://example.com/feed.xml")

    assert_equal "t", result[:feed].title
    assert_equal "記事", result[:feed].entries.first.title
  end

  test "BINARY の本文に不正なバイト列があっても、除いてパースする" do
    xml = "<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>テスト\xFF</title>" \
          "<link>https://example.com/</link></channel></rss>".b

    result = FeedNormalizer.normalize_and_parse(xml, "https://example.com/feed.xml")

    assert_equal "テスト", result[:feed].title
  end

  test "エンコーディングが不正な文字列には pre-parse フィルタを適用しない (Sentry も飛ばない)" do
    xml = "<rss>\xFF</rss>".dup.force_encoding("UTF-8")
    assert_not xml.valid_encoding?

    Sentry.expects(:capture_exception).never

    normalizer = FeedNormalizer.new(xml, "https://example.com/feed.xml")
    assert_equal xml, normalizer.send(:apply_pre_parse_filters, xml)
  end

  # #825: どの pre-parse フィルタも、巨大な文書を1回の正規表現で最後まで走査しないこと
  test "巨大な文書でも、どの pre-parse フィルタも Regexp.timeout を超えない" do
    items = "<item><title>日本語のタイトル&nbsp;</title><link>https://example.com/p?a=1&b=2</link>" \
            "<pubDate>金, 25 9月 2026 16:07:00 GMT</pubDate><description>本文 &amp; 説明</description></item>"
    xml = %(<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>t</title><link>https://example.com/</link>) +
          (items * 20_000) + "</channel></rss>"
    Sentry.expects(:capture_exception).never
    original = Regexp.timeout
    Regexp.timeout = 0.01
    begin
      normalizer = FeedNormalizer.new(xml, "https://example.com/feed.xml")
      normalizer.send(:apply_pre_parse_filters, xml)
      assert_equal %w[HtmlEntityFixer BareAmpersandEscaper LocalizedDateFixer], normalizer.instance_variable_get(:@applied_filters)
    ensure
      Regexp.timeout = original
    end
  end
end

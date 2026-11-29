class FeedNormalizer
  # Pre-parseフィルタ（XML文字列に対して適用）。順番に意味がある:
  # 使えない文字を消す → 名前付きエンティティを直す → 残った素の&を直す → 日時を直す
  PRE_PARSE_FILTERS = [
    FeedFilters::PreParse::InvalidXmlCharRemover,
    FeedFilters::PreParse::HtmlEntityFixer,
    FeedFilters::PreParse::BareAmpersandEscaper,
    FeedFilters::PreParse::LocalizedDateFixer,
    FeedFilters::PreParse::AtomNamespaceFixer
  ].freeze

  # Post-parseフィルタ（パース済みオブジェクトに対して適用）
  POST_PARSE_FILTERS = [
    FeedFilters::PostParse::RelativeUrlResolver
    # 将来的に追加予定:
    # FeedFilters::PostParse::DateNormalizer
  ].freeze

  def self.normalize_and_parse(raw_xml, feed_url)
    new(raw_xml, feed_url).normalize_and_parse
  end

  def initialize(raw_xml, feed_url)
    @raw_xml = raw_xml
    @feed_url = feed_url
    @applied_filters = []
    @filter_details = {}
  end

  def normalize_and_parse
    # Step 0: エンコーディングをUTF-8に正規化（HTTPレスポンスがBINARYの場合がある）
    ensure_utf8_encoding!

    # Step 1: Pre-parseフィルタを適用（XML文字列レベル）
    normalized_xml = apply_pre_parse_filters(@raw_xml)

    # Step 2: Feedjiraでパース
    begin
      feed = Feedjira.parse(normalized_xml)
    rescue Feedjira::NoParserAvailable => e
      Rails.logger.error "[FeedNormalizer] Failed to parse feed even after normalization: #{e.message}"
      raise e
    end

    # Step 3: Post-parseフィルタを適用（オブジェクトレベル）
    normalized_feed = apply_post_parse_filters(feed)

    # 結果を返す
    {
      feed: normalized_feed,
      applied_filters: @applied_filters,
      filter_details: @filter_details
    }
  end

  private

  def ensure_utf8_encoding!
    return if @raw_xml.encoding == Encoding::UTF_8 && @raw_xml.valid_encoding?

    # HTTPレスポンスはASCII-8BIT（BINARY）で返ることがある。また、charset=utf-8 を名乗りながら
    # 不正なバイト列を含むこともある (#929)。どちらも実際のバイト列はほぼUTF-8なので、
    # UTF-8として解釈し、不正なバイト列は除去する。
    @raw_xml = @raw_xml.dup.force_encoding("UTF-8").scrub("")
  end

  # 先頭 (UTF-8 の BOM と ASCII の空白を無視) が "<" で始まるものだけをXMLとみなす。
  # Feedjira は JSON Feed もパースできるが、pre-parseフィルタはXML前提 (&amp; へのエスケープ等) なので
  # JSON に適用すると壊れる。また、エンコーディングが不正な文字列にmatch?を呼ぶとArgumentErrorになるので、
  # その場合もフィルタ全体を適用しない (ensure_utf8_encoding! で除去済みのはずなので、保険)
  LOOKS_LIKE_XML = /\A﻿?[ \t\r\n]*</

  def looks_like_xml?(xml_content)
    xml_content.valid_encoding? && xml_content.match?(LOOKS_LIKE_XML)
  end

  def apply_pre_parse_filters(xml_content)
    return xml_content unless looks_like_xml?(xml_content)

    normalized_xml = xml_content

    PRE_PARSE_FILTERS.each do |filter_class|
      filter = filter_class.new
      metadata = { feed_url: @feed_url }

      begin
        next unless filter.applicable?(normalized_xml, metadata)

        Rails.logger.info "[FeedNormalizer] Applying pre-parse filter: #{filter_class.name}"
        normalized_xml = filter.apply(normalized_xml, metadata)

        if filter.applied
          @applied_filters << filter_class.name.demodulize
          @filter_details[filter_class.name.demodulize] = filter.details
        end
      rescue StandardError => e
        # フィルタのバグで取り込み全体を止めない。直す前の文字列のまま次のフィルタに進む
        Rails.logger.error "[FeedNormalizer] Pre-parse filter #{filter_class.name} failed: #{e.class}: #{e.message}"
        Sentry.capture_exception(e, extra: { feed_url: @feed_url, filter: filter_class.name })
      end
    end

    normalized_xml
  end

  def apply_post_parse_filters(feed)
    normalized_feed = feed

    POST_PARSE_FILTERS.each do |filter_class|
      filter = filter_class.new
      metadata = { feed_url: @feed_url }

      begin
        next unless filter.applicable?(normalized_feed, metadata)

        Rails.logger.info "[FeedNormalizer] Applying post-parse filter: #{filter_class.name}"
        normalized_feed = filter.apply(normalized_feed, metadata)

        if filter.applied
          @applied_filters << filter_class.name.demodulize
          @filter_details[filter_class.name.demodulize] = filter.details
        end
      rescue StandardError => e
        # フィルタのバグで取り込み全体を止めない。次のフィルタに進むが、RelativeUrlResolverなどは
        # feedオブジェクトを直接書き換えるため、例外が起きた時点までの変更は残ったままになりうる
        Rails.logger.error "[FeedNormalizer] Post-parse filter #{filter_class.name} failed: #{e.class}: #{e.message}"
        Sentry.capture_exception(e, extra: { feed_url: @feed_url, filter: filter_class.name })
      end
    end

    normalized_feed
  end
end

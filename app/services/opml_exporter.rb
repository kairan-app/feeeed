class OpmlExporter
  ILLEGAL_XML_CHARS = /[\x00-\x08\x0B\x0C\x0E-\x1F\x7F\uFFFE\uFFFF]/

  def self.export(user)
    new(user).export
  end

  def initialize(user)
    @user = user
  end

  def export
    require "nokogiri"

    subscriptions = @user.subscriptions.includes(:channel, :subscription_tags).order(created_at: :desc, id: :desc).to_a
    tags = @user.subscription_tags.ordered.to_a

    by_tag_id, untagged = partition_subscriptions(subscriptions)

    builder = Nokogiri::XML::Builder.new(encoding: "UTF-8") do |xml|
      xml.opml(version: "2.0") do
        xml.head do
          xml.title "rururu Subscriptions (@#{sanitize_xml(@user.name)})"
          xml.dateCreated Time.current.rfc2822
        end
        xml.body do
          tags.each do |tag|
            tagged_subscriptions = by_tag_id[tag.id]
            next if tagged_subscriptions.empty?

            tag_name = sanitize_xml(tag.name)
            xml.outline(text: tag_name, title: tag_name) do
              tagged_subscriptions.each do |subscription|
                append_channel_outline(xml, subscription.channel)
              end
            end
          end

          untagged.each do |subscription|
            append_channel_outline(xml, subscription.channel)
          end
        end
      end
    end

    builder.to_xml
  end

  private

  def partition_subscriptions(subscriptions)
    by_tag_id = Hash.new { |hash, key| hash[key] = [] }
    untagged = []

    subscriptions.each do |subscription|
      # 本人のタグだけを見る。他人のタグしか付いていない購読も、タグ無しとして必ず書き出す
      own_tags = subscription.subscription_tags.select { |tag| tag.user_id == @user.id }

      if own_tags.empty?
        untagged << subscription
      else
        own_tags.each do |tag|
          by_tag_id[tag.id] << subscription
        end
      end
    end

    [ by_tag_id, untagged ]
  end

  def append_channel_outline(xml, channel)
    title = sanitize_xml(channel.title)
    attributes = {
      type: "rss",
      text: title,
      title: title,
      xmlUrl: sanitize_xml(channel.feed_url)
    }
    attributes[:htmlUrl] = sanitize_xml(channel.site_url) if channel.site_url.present?
    attributes[:description] = sanitize_xml(channel.description) if channel.description.present?

    xml.outline(attributes)
  end

  def sanitize_xml(value)
    value.to_s.gsub(ILLEGAL_XML_CHARS, "")
  end
end

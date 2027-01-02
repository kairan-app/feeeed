# frozen_string_literal: true

module Mutations
  class RequestChannelFetch < BaseMutation
    description "登録済みチャンネルの新着記事取得ジョブをキューに積む。"

    argument :channel_id, ID, required: false, description: "取得をリクエストするチャンネルのID。"
    argument :feed_url, String, required: false, description: "取得をリクエストするチャンネルのフィードURL。"

    field :channel, Types::ChannelType, null: true
    field :enqueued, Boolean, null: false
    field :errors, [ String ], null: false

    def resolve(channel_id: nil, feed_url: nil)
      user = context[:current_user]
      raise GraphQL::ExecutionError, "Authentication required" if user.nil?

      normalized_id = channel_id.to_s.strip.presence
      normalized_url = feed_url.to_s.strip.presence
      if normalized_id.nil? && normalized_url.nil?
        return { channel: nil, enqueued: false, errors: [ "channelId or feedUrl is required" ] }
      end

      channel = find_channel(channel_id: normalized_id, feed_url: normalized_url)
      return { channel: nil, enqueued: false, errors: [ "Channel not found" ] } if channel.nil?
      return { channel: nil, enqueued: false, errors: [ "Channel is stopped" ] } if channel.stopper.present?

      ChannelItemsUpdaterJob.perform_later(channel_id: channel.id)

      { channel: channel, enqueued: true, errors: [] }
    end

    private

    def find_channel(channel_id:, feed_url:)
      return nil if channel_id && !channel_id.match?(/\A\d+\z/)

      if channel_id && feed_url
        Channel.find_by(id: channel_id, feed_url: feed_url)
      elsif channel_id
        Channel.find_by(id: channel_id)
      else
        Channel.find_by(feed_url: feed_url)
      end
    end
  end
end

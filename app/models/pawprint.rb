class Pawprint < ApplicationRecord
  belongs_to :user
  belongs_to :item

  validates :user_id, presence: true, uniqueness: { scope: :item_id }
  validates :item_id, presence: true, uniqueness: { scope: :user_id }
  validates :memo, length: { maximum: 300 }

  after_create_commit { PawprintCreationNotifierJob.perform_later(self.id) }
  after_create_commit :enqueue_sync_create
  after_update_commit :enqueue_sync_update, if: :saved_change_to_memo?
  before_destroy :capture_sync_delete_target
  after_destroy_commit :enqueue_sync_delete

  # トップページ用のスコープ
  scope :recent_with_associations, -> {
    includes(:user, item: :channel)
      .order(id: :desc)
  }

  class << self
    def ransackable_attributes(auth_object = nil)
      %w[memo created_at]
    end

    def ransackable_associations(auth_object = nil)
      %w[item]
    end
  end

  def to_discord_embed
    channel = item.channel
    {
      author: { name: [ channel.title, item.url_host ].compact.join(" | "), url: channel.site_url },
      title: item.title,
      description: memo.present? ? "💬 #{memo}" : nil,
      url: item.url,
      thumbnail: { url: item.image_url },
      timestamp: self.created_at.iso8601
    }
  end

  def to_slack_block
    channel = item.channel

    block = [
      {
        "type": "divider"
      },
      {
        "type": "context",
        "elements": [
          channel.image_url.present? ? { "type": "image", "image_url": channel.image_url, "alt_text": channel.title } : nil,
          {
            "type": "mrkdwn",
            "text": channel.site_url ? "<#{channel.site_url}|#{channel.title}>" : channel.title
          }
        ].compact
      },
      {
        type: "section",
        text: {
          type: "mrkdwn",
          text: [
            "*<#{item.url}|#{item.title}>*",
            memo.present? ? "💬 #{memo}" : nil,
            self.created_at.strftime("%Y-%m-%d %H:%M")
          ].compact.join("\n")
        }
      }
    ]

    if item.image_url.present?
      block.last[:accessory] = {
        type: "image",
        image_url: item.image_url,
        alt_text: item.title
      }
    end

    block
  end

  private

  def enqueue_sync_create
    enqueue_sync_upsert
  end

  def enqueue_sync_update
    enqueue_sync_upsert
  end

  def enqueue_sync_upsert
    return unless PawprintSyncClient.enabled?

    PawprintSyncJob.perform_later(action: "upsert", pawprint_id: id)
  end

  def capture_sync_delete_target
    return unless PawprintSyncClient.enabled?
    return if destroyed_by_user_deletion?

    @sync_delete_target = {
      user_id: user_id,
      google_sub: user&.google_guid,
      item_url: item&.url
    }
  end

  def enqueue_sync_delete
    return unless PawprintSyncClient.enabled?
    return if @sync_delete_target.blank?

    PawprintSyncJob.perform_later(action: "delete", **@sync_delete_target)
  end

  # 退会 (User の dependent: :destroy) による削除か。
  # 退会しても Kenbun に移した記録は残したいので、このときは削除を伝えない
  def destroyed_by_user_deletion?
    destroyed_by_association&.active_record == User
  end
end

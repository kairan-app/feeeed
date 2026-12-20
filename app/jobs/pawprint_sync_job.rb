class PawprintSyncJob < ApplicationJob
  queue_as :default

  retry_on Faraday::Error, PawprintSyncClient::ServerError, wait: :polynomially_longer, attempts: 5

  def perform(action:, pawprint_id: nil, user_id: nil, google_sub: nil, item_url: nil)
    return unless PawprintSyncClient.enabled?

    case action.to_s
    when "upsert"
      sync_upsert(pawprint_id)
    when "delete"
      sync_delete(user_id:, google_sub:, item_url:)
    end
  end

  private

  def sync_upsert(pawprint_id)
    pawprint = Pawprint.includes(:user, item: :channel).find_by(id: pawprint_id)
    return if pawprint.nil?

    payload = PawprintSyncClient.serialize(pawprint)
    return if payload.nil?

    PawprintSyncClient.upsert_items([ payload ])
  end

  def sync_delete(user_id:, google_sub:, item_url:)
    return if google_sub.blank? || item_url.blank?

    if user_id.present?
      remaining = Pawprint
        .joins(:item)
        .includes(:user, item: :channel)
        .where(user_id: user_id, items: { url: item_url })
        .order(updated_at: :desc, id: :desc)
        .first

      if remaining
        payload = PawprintSyncClient.serialize(remaining)
        PawprintSyncClient.upsert_items([ payload ]) if payload
        return
      end
    end

    PawprintSyncClient.delete_item(google_sub: google_sub, item_url: item_url)
  end
end

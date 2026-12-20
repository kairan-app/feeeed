class PawprintSyncClient
  MAX_URL_LENGTH = 2048
  DEFAULT_BATCH_SIZE = 200

  class Error < StandardError; end
  class ServerError < Error; end
  class ClientError < Error; end

  class << self
    def enabled?
      sync_url.present? && sync_token.present?
    end

    def sync_url
      ENV["PAWPRINT_SYNC_URL"].presence
    end

    def sync_token
      ENV["PAWPRINT_SYNC_TOKEN"].presence
    end

    def serialize(pawprint)
      user = pawprint.user
      item = pawprint.item
      channel = item&.channel
      return nil if user.nil? || item.nil? || user.google_guid.blank? || user.email.blank?

      item_url = valid_http_url(item.url)
      return nil if item_url.nil?

      {
        google_sub: user.google_guid,
        email: user.email,
        item_url: item_url,
        title: item.title.presence,
        site_url: valid_http_url(channel&.site_url),
        feed_url: valid_http_url(channel&.feed_url),
        image_url: valid_http_url(item.image_url),
        comment: pawprint.memo.presence,
        created_at: pawprint.created_at.utc.iso8601(3),
        updated_at: pawprint.updated_at&.utc&.iso8601(3)
      }
    end

    def upsert_items(items_payload)
      return { "synced" => 0, "skipped" => 0 } if items_payload.empty?

      response = connection.post(sync_url) do |req|
        req.headers["Authorization"] = "Bearer #{sync_token}"
        req.headers["Content-Type"] = "application/json"
        req.body = { items: items_payload }.to_json
      end

      handle_response(response)
    end

    def delete_item(google_sub:, item_url:)
      response = connection.delete(sync_url) do |req|
        req.headers["Authorization"] = "Bearer #{sync_token}"
        req.headers["Content-Type"] = "application/json"
        req.body = { google_sub: google_sub, item_url: item_url }.to_json
      end

      handle_response(response)
    end

    def backfill(scope: Pawprint.all, batch_size: DEFAULT_BATCH_SIZE, dry_run: false, io: $stdout)
      merged = {}
      total_pawprints = 0
      skipped_invalid = 0

      scope.includes(:user, item: :channel).find_each do |pawprint|
        total_pawprints += 1
        payload = serialize(pawprint)
        if payload.nil?
          skipped_invalid += 1
          next
        end

        key = [ pawprint.user_id, payload[:item_url] ]
        merged[key] = merge_payload(merged[key], payload)
      end

      records = merged.values.sort_by { |record| record[:created_at] }
      batches = 0
      synced = 0
      skipped = 0

      records.each_slice(batch_size) do |slice|
        batches += 1
        if dry_run
          synced += slice.size
        else
          result = upsert_items(slice)
          synced += result["synced"].to_i
          skipped += result["skipped"].to_i
        end
        io&.puts("Batch #{batches}: sent #{slice.size} items (total synced=#{synced}, skipped=#{skipped})")
      end

      {
        total_pawprints: total_pawprints,
        unique_items: records.size,
        skipped_invalid: skipped_invalid,
        batches: batches,
        synced: synced,
        skipped: skipped
      }
    end

    private

    def connection
      Faraday.new do |f|
        f.options.open_timeout = 5
        f.options.timeout = 30
      end
    end

    def handle_response(response)
      case response.status
      when 200..299
        response.body.present? ? JSON.parse(response.body) : {}
      when 429, 500..599
        raise ServerError, "Sync endpoint returned HTTP #{response.status}: #{response.body}"
      else
        raise ClientError, "Sync endpoint returned HTTP #{response.status}: #{response.body}"
      end
    end

    def valid_http_url(raw)
      return nil if raw.blank?

      url = raw.to_s.strip
      return nil if url.length > MAX_URL_LENGTH

      uri = URI.parse(url)
      return nil unless uri.is_a?(URI::HTTP) && uri.host.present?

      url
    rescue URI::InvalidURIError
      nil
    end

    def merge_payload(existing, incoming)
      return incoming if existing.nil?

      earliest_created_at = [ existing[:created_at], incoming[:created_at] ].min
      latest_updated_at = [ existing[:updated_at], incoming[:updated_at] ].compact.max

      preferred =
        if existing[:comment].present? && incoming[:comment].blank?
          existing
        elsif incoming[:comment].present? && existing[:comment].blank?
          incoming
        elsif (incoming[:updated_at] || incoming[:created_at]) >= (existing[:updated_at] || existing[:created_at])
          incoming
        else
          existing
        end

      fallback = (preferred.equal?(existing) ? incoming : existing)

      preferred.merge(
        title: preferred[:title] || fallback[:title],
        site_url: preferred[:site_url] || fallback[:site_url],
        feed_url: preferred[:feed_url] || fallback[:feed_url],
        image_url: preferred[:image_url] || fallback[:image_url],
        created_at: earliest_created_at,
        updated_at: latest_updated_at
      )
    end
  end
end

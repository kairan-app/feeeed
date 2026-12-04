# frozen_string_literal: true

module Mutations
  class CreatePawprint < BaseMutation
    UNSPECIFIED = Object.new.freeze

    description "記事URLをキーに足あと(Pawprint)を作成する。既に足あとがある場合は冪等に扱う。"

    argument :item_url, String, required: true, description: "足あとを付ける記事のURL。"
    argument :memo, String, required: false, description: "足あとに添えるメモ (最大300文字)。"

    field :pawprint, Types::PawprintType, null: true
    field :errors, [ String ], null: false

    def resolve(item_url:, memo: UNSPECIFIED)
      user = context[:current_user]
      raise GraphQL::ExecutionError, "Authentication required" if user.nil?

      url = item_url.to_s.strip
      return { pawprint: nil, errors: [ "itemUrl can't be blank" ] } if url.empty?

      item = find_item_by_url(user:, url:)
      return { pawprint: nil, errors: [ "Item not found" ] } if item.nil?

      pawprint = upsert_pawprint(user:, item:, memo:)
      if pawprint.errors.any?
        { pawprint: nil, errors: pawprint.errors.full_messages }
      else
        { pawprint: pawprint, errors: [] }
      end
    end

    private

    def find_item_by_url(user:, url:)
      candidates = [ url, encode_url(url) ].uniq
      items = Item.where(url: candidates).order(id: :desc).to_a
      return nil if items.empty?
      return items.first if items.size == 1

      pawed_item_ids = user.pawprints.where(item_id: items.map(&:id)).pluck(:item_id).to_set
      pawed_match = items.find { |item| pawed_item_ids.include?(item.id) }
      return pawed_match if pawed_match

      subscribed_channel_ids = user.subscriptions.where(channel_id: items.map(&:channel_id).uniq).pluck(:channel_id).to_set
      subscribed_match = items.find { |item| subscribed_channel_ids.include?(item.channel_id) }
      subscribed_match || items.first
    end

    def upsert_pawprint(user:, item:, memo:)
      retried = false
      begin
        pawprint = user.pawprints.find_or_initialize_by(item: item)
        if pawprint.new_record?
          pawprint.memo = (memo == UNSPECIFIED) ? nil : memo.presence
          pawprint.save
        elsif memo != UNSPECIFIED
          pawprint.update(memo: memo.presence)
        end
        pawprint
      rescue ActiveRecord::RecordNotUnique
        raise if retried

        retried = true
        retry
      end
    end

    # Channel#fetch_and_save_items と同じルールでマルチバイト文字・引用符をパーセントエンコードする
    def encode_url(url)
      url.chars.map { |char|
        if char.bytesize > 1
          URI.encode_www_form_component(char)
        elsif char == '"'
          "%22"
        else
          char
        end
      }.join
    end
  end
end

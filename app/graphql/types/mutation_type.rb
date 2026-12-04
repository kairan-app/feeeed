# frozen_string_literal: true

module Types
  class MutationType < Types::BaseObject
    field :create_pawprint, mutation: Mutations::CreatePawprint
    field :request_channel_fetch, mutation: Mutations::RequestChannelFetch
  end
end

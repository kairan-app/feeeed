# frozen_string_literal: true

module Types
  class MutationType < Types::BaseObject
    field :create_pawprint, mutation: Mutations::CreatePawprint
  end
end

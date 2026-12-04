class AddHashIndexOnUrlToItems < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    # items.url は最大 4096 文字で PostgreSQL の B-tree 上限 (2704 bytes) を超えるレコードがあるため hash インデックスを使う
    add_index :items, :url, using: :hash, algorithm: :concurrently
  end
end

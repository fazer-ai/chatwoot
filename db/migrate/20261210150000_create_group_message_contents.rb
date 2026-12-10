# WhatsApp group replicas (#1128): a group message delivered to several of the account's inboxes is
# one thin row per replica conversation, and its content, attributes and file live once here.
class CreateGroupMessageContents < ActiveRecord::Migration[7.2]
  disable_ddl_transaction!

  def up
    create_table :group_message_contents, if_not_exists: true do |t|
      t.bigint :account_id, null: false
      t.bigint :group_contact_id, null: false
      t.string :source_id, null: false
      t.text :content
      t.text :processed_message_content
      t.json :content_attributes, default: {}
      # The replica row whose attachments are the file of every row that points here.
      t.bigint :attachments_message_id
      t.timestamps
    end
    add_index :group_message_contents, [:group_contact_id, :source_id], unique: true, if_not_exists: true
    add_index :group_message_contents, :account_id, if_not_exists: true
    add_index :group_message_contents, :content, using: :gin, opclass: :gin_trgm_ops, if_not_exists: true,
                                                 name: 'index_group_message_contents_on_content'

    add_column :messages, :group_message_content_id, :bigint, if_not_exists: true
    add_index :messages, :group_message_content_id, where: 'group_message_content_id IS NOT NULL', algorithm: :concurrently,
                                                    if_not_exists: true
  end

  def down
    remove_index :messages, :group_message_content_id, if_exists: true
    remove_column :messages, :group_message_content_id, if_exists: true
    drop_table :group_message_contents, if_exists: true
  end
end

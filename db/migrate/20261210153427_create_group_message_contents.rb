# WhatsApp group replicas (#1128): a group message delivered to several of the account's inboxes is
# one thin row per replica conversation, and its text and file live once here.
class CreateGroupMessageContents < ActiveRecord::Migration[7.2]
  disable_ddl_transaction!

  def up
    create_contents
    add_index :messages, :group_message_content_id, where: 'group_message_content_id IS NOT NULL', algorithm: :concurrently,
                                                    if_not_exists: true
  end

  # The table and the column, without the index on messages. Also run by RestoreWhatsappGroupsAfterUpgrade
  # (#1146), which comes before this migration and runs today's code, and that code reads the column: an
  # upgrade from a release before both runs this there first, and here it finds everything in place.
  def create_contents
    create_table :group_message_contents, if_not_exists: true do |t|
      t.bigint :account_id, null: false
      t.bigint :group_contact_id, null: false
      t.string :source_id, null: false
      t.text :content
      t.text :processed_message_content
      # The replica row whose attachments are the file of every row that points here.
      t.bigint :attachments_message_id
      # The provider's timestamp of the edit the text holds and the text before the first edit, which
      # each replica's row would otherwise keep for itself, out of order with the others.
      t.bigint :edited_at
      t.text :previous_content
      t.timestamps
    end
    add_index :group_message_contents, [:group_contact_id, :source_id], unique: true, if_not_exists: true
    add_index :group_message_contents, :account_id, if_not_exists: true
    add_index :group_message_contents, :content, using: :gin, opclass: :gin_trgm_ops, if_not_exists: true,
                                                 name: 'index_group_message_contents_on_content'

    add_column :messages, :group_message_content_id, :bigint, if_not_exists: true
  end

  # A replica's row may have no text but the record's, and its file may sit on another replica's row:
  # dropping the table with records in it would empty those messages.
  def down
    if table_exists?(:group_message_contents) && select_value('SELECT 1 FROM group_message_contents LIMIT 1')
      raise ActiveRecord::IrreversibleMigration,
            'group_message_contents holds the text and files of WhatsApp group replica messages. Turn the replicas off in every ' \
            'account and run `rails whatsapp_groups:materialize_replicas` before rolling this back'
    end

    remove_index :messages, :group_message_content_id, if_exists: true
    remove_column :messages, :group_message_content_id, if_exists: true
    drop_table :group_message_contents, if_exists: true
  end
end

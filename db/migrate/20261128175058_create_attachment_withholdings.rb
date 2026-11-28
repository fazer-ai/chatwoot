class CreateAttachmentWithholdings < ActiveRecord::Migration[7.1]
  # The record of a file taken out of a conversation, kept apart from the attachment: nothing that
  # writes or publishes an attachment's meta reaches it, and it survives the message being deleted.
  # The attachment only carries `withheld_at`, so the serializers can tell without a query. Adding a
  # nullable column with no default does not rewrite the attachments table.
  def up
    create_table :attachment_withholdings do |t|
      t.integer :account_id, null: false
      t.integer :conversation_id, null: false
      t.integer :message_id, null: false
      t.integer :attachment_id, null: false
      t.bigint :blob_id
      t.bigint :original_blob_id
      t.string :checksum
      t.string :withheld_by_type, null: false
      t.bigint :withheld_by_id, null: false
      t.integer :original_file_type, null: false
      t.string :original_external_url
      t.jsonb :original_meta, null: false, default: {}
      t.timestamps
    end
    add_index :attachment_withholdings, :attachment_id, unique: true
    add_index :attachment_withholdings, :blob_id
    add_index :attachment_withholdings, :account_id

    add_column :attachments, :withheld_at, :datetime
  end

  # Dropping the table would orphan the files it owns and make their old addresses servable again.
  # Undoing this takes a decision about every withheld file, not a rollback.
  def down
    raise ActiveRecord::IrreversibleMigration
  end
end

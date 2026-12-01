class AddSentViaInboxIdToMessages < ActiveRecord::Migration[8.0]
  def change
    add_column :messages, :sent_via_inbox_id, :bigint
  end
end

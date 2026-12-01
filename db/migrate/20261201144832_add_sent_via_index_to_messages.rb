# Finds the reserved send-as replies of a group's threads (Whatsapp::Groups::SendAs) without
# reading their history: only a group reply sent as another member inbox has the column set.
class AddSentViaIndexToMessages < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  def change
    add_index :messages, [:conversation_id, :account_id], name: 'index_messages_on_sent_via_conversation',
                                                          where: 'sent_via_inbox_id IS NOT NULL', algorithm: :concurrently
  end
end

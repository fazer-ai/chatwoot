# Finds the reserved send-as replies of a group (Whatsapp::Groups::SendAs) by their reserved id
# without reading anything else: only a group reply sent as another member inbox has the column
# set, and the echo lookup asks for one reserved id.
class AddSentViaIndexToMessages < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  def change
    add_index :messages, "((content_attributes #>> '{}')::jsonb ->> 'pending_source_id')", name: 'index_messages_on_sent_via_pending_source_id',
                                                                                           where: 'sent_via_inbox_id IS NOT NULL',
                                                                                           algorithm: :concurrently
  end
end

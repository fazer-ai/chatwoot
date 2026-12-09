# The hidden inbox WhatsApp groups are kept in takes a neutral name (#1100): code that names a conversation's inbox
# without going through Conversations::ShownInbox, such as Enterprise SLA exports and alerts, prints it to people.
class RenameWhatsappGroupsSystemInbox < ActiveRecord::Migration[7.1]
  def up
    execute <<~SQL.squish
      UPDATE inboxes SET name = 'WhatsApp', updated_at = NOW()
      WHERE whatsapp_groups_system = TRUE AND name = 'Grupos do WhatsApp'
    SQL
  end

  def down
    execute <<~SQL.squish
      UPDATE inboxes SET name = 'Grupos do WhatsApp', updated_at = NOW()
      WHERE whatsapp_groups_system = TRUE AND name = 'WhatsApp'
    SQL
  end
end

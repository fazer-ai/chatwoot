# A WhatsApp group's membership holds the group's JID, and replies, edits and revokes are
# addressed to it (Whatsapp::Groups::SendAs.group_id). Before only the provider could make one
# (ContactInboxBuilder), an API request could write a membership under any source_id. One that
# names a group other than its contact's is retired as left: it neither owns the group nor
# replies there, and the provider's next delivery for the group records the real membership.
class RetireGroupMembershipsOffTheirGroup < ActiveRecord::Migration[7.2]
  def up
    execute <<~SQL.squish
      UPDATE contact_inboxes SET group_left_at = NOW(), updated_at = NOW()
      FROM contacts
      WHERE contacts.id = contact_inboxes.contact_id
        AND contacts.group_type = 1
        AND contact_inboxes.group_left_at IS NULL
        AND COALESCE(contacts.identifier, '') <> ''
        AND split_part(contact_inboxes.source_id, '@', 1) <> split_part(contacts.identifier, '@', 1)
    SQL
  end

  def down; end
end

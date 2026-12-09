# Each account keeps its WhatsApp group conversations in one hidden system inbox (#1050), and a
# group is simply on or off in each real inbox that is in it.
#
# A group the installation was already using stays on (#1083): where the owner model had it owned
# or answered (`group_role` owner or reply), and in each real inbox that holds a conversation of it,
# while that inbox's number is still in the group. `group_role` goes away here, so that is captured
# first, as the flag alone. Turning the group on the way the product does (system inbox, filing
# boundary, who sees it) and moving the history out of the real inboxes needs the code this release
# ships, and is RestoreWhatsappGroupsAfterUpgrade's (Whatsapp::Groups::UpgradeRestore), which reads
# a group on with no row in the system inbox as one this migration kept. An installation that never
# used groups has none of these and starts with every group off.
class AddWhatsappGroupsSystemInbox < ActiveRecord::Migration[8.0]
  def up
    add_column :inboxes, :whatsapp_groups_system, :boolean, default: false, null: false
    add_index :inboxes, :account_id, unique: true, where: 'whatsapp_groups_system', name: 'index_inboxes_on_account_id_whatsapp_groups_system'

    add_column :contact_inboxes, :group_enabled, :boolean, default: false, null: false
    keep_groups_in_use
    remove_column :contact_inboxes, :group_role
  end

  def down
    add_column :contact_inboxes, :group_role, :integer, default: 0, null: false
    remove_column :contact_inboxes, :group_enabled

    remove_index :inboxes, name: 'index_inboxes_on_account_id_whatsapp_groups_system'
    remove_column :inboxes, :whatsapp_groups_system
  end

  private

  # owner = 1 and reply = 2 in the owner model's enum, and group = 1 for contacts and conversations.
  def keep_groups_in_use
    execute <<~SQL.squish
      UPDATE contact_inboxes SET group_enabled = TRUE
      FROM contacts, inboxes
      WHERE contacts.id = contact_inboxes.contact_id AND contacts.group_type = 1
        AND inboxes.id = contact_inboxes.inbox_id AND inboxes.channel_type = 'Channel::Whatsapp'
        AND contact_inboxes.group_left_at IS NULL
        AND (
          contact_inboxes.group_role IN (1, 2)
          OR EXISTS (
            SELECT 1 FROM conversations
            WHERE conversations.contact_id = contact_inboxes.contact_id
              AND conversations.inbox_id = contact_inboxes.inbox_id
              AND conversations.group_type = 1
          )
        )
    SQL
  end
end

# Each account keeps its WhatsApp group conversations in one hidden system inbox (#1050), and a
# group is simply on or off in each real inbox that is in it. No data is carried over from the
# owner model: every group starts off.
class AddWhatsappGroupsSystemInbox < ActiveRecord::Migration[8.0]
  def change
    add_column :inboxes, :whatsapp_groups_system, :boolean, default: false, null: false
    add_index :inboxes, :account_id, unique: true, where: 'whatsapp_groups_system', name: 'index_inboxes_on_account_id_whatsapp_groups_system'

    add_column :contact_inboxes, :group_enabled, :boolean, default: false, null: false
    remove_column :contact_inboxes, :group_role, :integer, default: 0, null: false
  end
end

class AddGroupRoleToContactInboxes < ActiveRecord::Migration[8.0]
  def change
    add_column :contact_inboxes, :group_role, :integer, default: 0, null: false
    add_column :contact_inboxes, :group_last_activity_at, :datetime
  end
end

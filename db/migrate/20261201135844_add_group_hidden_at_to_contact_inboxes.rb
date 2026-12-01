class AddGroupHiddenAtToContactInboxes < ActiveRecord::Migration[8.0]
  def change
    add_column :contact_inboxes, :group_hidden_at, :datetime
  end
end

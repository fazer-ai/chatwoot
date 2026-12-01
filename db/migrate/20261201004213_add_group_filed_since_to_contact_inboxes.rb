class AddGroupFiledSinceToContactInboxes < ActiveRecord::Migration[8.0]
  def change
    add_column :contact_inboxes, :group_filed_since, :datetime
  end
end

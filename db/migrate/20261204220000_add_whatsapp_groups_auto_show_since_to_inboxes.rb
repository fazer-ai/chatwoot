class AddWhatsappGroupsAutoShowSinceToInboxes < ActiveRecord::Migration[8.0]
  def change
    add_column :inboxes, :whatsapp_groups_auto_show_since, :datetime
  end
end

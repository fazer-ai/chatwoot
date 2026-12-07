# The order of a number's membership events in a WhatsApp group, kept apart from whether it is in
# it (ContactInbox#group_membership_at, #group_departures).
class AddGroupMembershipClockToContactInboxes < ActiveRecord::Migration[7.1]
  def change
    add_column :contact_inboxes, :group_membership_at, :datetime
    add_column :contact_inboxes, :group_departures, :integer, default: 0, null: false
  end
end

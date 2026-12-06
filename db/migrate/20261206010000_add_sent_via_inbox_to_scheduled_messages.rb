# The number a scheduled message in a WhatsApp group leaves through, picked when it is scheduled
# (#1050), and the reason it did not go out when it fails.
class AddSentViaInboxToScheduledMessages < ActiveRecord::Migration[7.1]
  def change
    add_column :scheduled_messages, :sent_via_inbox_id, :bigint
    add_column :scheduled_messages, :failure_reason, :string
    add_column :recurring_scheduled_messages, :sent_via_inbox_id, :bigint
  end
end

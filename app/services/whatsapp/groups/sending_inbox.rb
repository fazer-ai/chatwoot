# The inbox whose number sent an outgoing message of a group conversation.
#
# Usually the conversation's own inbox. A conversation moved to a new owner
# (Whatsapp::Groups::OwnerChange) keeps the messages the old number sent, and WhatsApp
# accepts an edit or a revoke of a message only from the number that sent it, so those go
# out through the old inbox. Nil when that inbox no longer exists: nothing can reach the
# message on WhatsApp any more.
module Whatsapp::Groups::SendingInbox
  KEY = 'group_previous_senders'.freeze

  def self.for(message, conversation: message.conversation)
    return conversation.inbox unless message.outgoing?

    sender = Array(conversation.additional_attributes.to_h[KEY]).find { |entry| message.id <= entry['through_message_id'].to_i }
    return conversation.inbox if sender.nil?

    Inbox.find_by(id: sender['inbox_id'], account_id: message.account_id)
  end
end

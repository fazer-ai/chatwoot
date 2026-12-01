# The inbox whose number sent an outgoing message.
#
# Usually the conversation's own inbox. A group conversation moved to a new owner
# (Whatsapp::Groups::OwnerChange) keeps the messages the old number sent, and WhatsApp
# accepts an edit or a revoke of a message only from the number that sent it, so those go
# out through the inbox recorded on the message itself (`sent_via_inbox_id`, written by the
# server when the send is dispatched or when the thread moves, never taken from a request).
# Nil when that inbox no longer exists: nothing can reach the message on WhatsApp any more.
module Whatsapp::Groups::SendingInbox
  def self.for(message, conversation: message.conversation)
    return conversation.inbox unless message.outgoing? && message.sent_via_inbox_id.present?
    return conversation.inbox if message.sent_via_inbox_id == conversation.inbox_id

    Inbox.find_by(id: message.sent_via_inbox_id, account_id: message.account_id)
  end
end

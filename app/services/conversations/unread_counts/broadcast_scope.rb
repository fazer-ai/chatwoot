class Conversations::UnreadCounts::BroadcastScope
  attr_reader :event

  def initialize(event)
    @event = event
  end

  def perform
    return [conversation.account, conversation.audience_members] if conversation.present?

    deleted_conversation_scope
  end

  private

  def conversation
    event.data[:conversation]
  end

  def deleted_conversation_scope
    conversation_data = event.data[:conversation_data]&.with_indifferent_access
    return if conversation_data.blank?

    account = Account.find_by(id: conversation_data[:account_id])
    return if account.blank?

    [account, inbox_members_for(account, conversation_data[:inbox_ids].presence || [conversation_data[:inbox_id]])]
  end

  # The members of the inboxes whose count held the conversation: its own, or for a WhatsApp group
  # every inbox whose number is in it. The push carries no data, only that counts changed.
  def inbox_members_for(account, inbox_ids)
    User.where(id: InboxMember.where(inbox_id: account.inboxes.where(id: inbox_ids).select(:id)).select(:user_id))
  end
end

# What a conversation payload shows from the conversation's messages.
class Conversations::MessageSummary
  def initialize(conversation)
    @conversation = conversation
  end

  # The fork keeps both rules on Conversation (dashboard_seed_message, last_non_activity_message):
  # a removed reaction is never the seed nor the preview. MessageSummaryQuery mirrors them for a page.
  def last_message
    @conversation.dashboard_seed_message
  end

  def last_non_activity_message
    @conversation.last_non_activity_message
  end

  def unread_count
    @conversation.unread_incoming_messages.count
  end
end

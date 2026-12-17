class Api::V1::Accounts::Contacts::ConversationsController < Api::V1::Accounts::Contacts::BaseController
  RESULTS_PER_PAGE = 25

  # Scoped to a conversation, this returns it with the ones created around it: the in-thread
  # navigation walks the whole history and never needs more than that.
  def index
    conversations = if params[:conversation_id].present?
                      conversation_with_neighbours(params[:conversation_id])
                    else
                      permitted_conversations.order(last_activity_at: :desc, id: :desc).limit(RESULTS_PER_PAGE)
                    end
    @conversations = Conversations::MessageSummaryLoader.new(conversations).perform
  end

  private

  def permitted_conversations
    conversations = Current.account.conversations.includes(
      :assignee, :contact, :taggings, :contact_inbox
    ).preload(
      :conversation_participants,
      inbox: :channel,
      ai_assignee: { avatar_attachment: [:blob] }
    ).where(contact_id: @contact.id)

    Conversations::PermissionFilterService.new(
      conversations,
      Current.user,
      Current.account
    ).perform
  end

  def conversation_with_neighbours(display_id)
    conversation = permitted_conversations.find_by!(display_id: display_id)

    [neighbour(conversation, :older), conversation, neighbour(conversation, :newer)].compact
  end

  def neighbour(conversation, direction)
    comparison = direction == :older ? '<' : '>'
    order = direction == :older ? :desc : :asc

    history_of(conversation)
      .where("(conversations.created_at, conversations.id) #{comparison} (?, ?)", conversation.created_at, conversation.id)
      .order(created_at: order, id: order)
      .first
  end

  # A WhatsApp group replica's history is its own inbox's: the group's replicas in the other inboxes are
  # the same group through another number (Whatsapp::Groups::Replicas), not earlier conversations of it.
  # The stored marker keeps that true for existing replicas after groups are switched off.
  def history_of(conversation)
    return permitted_conversations unless Whatsapp::Groups::Replicas.conversation?(conversation) ||
                                          Whatsapp::Groups::Consolidation.group_replica?(conversation)

    permitted_conversations.where(inbox_id: conversation.inbox_id)
  end
end

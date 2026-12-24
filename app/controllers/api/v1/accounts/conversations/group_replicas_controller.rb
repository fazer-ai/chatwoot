# The same WhatsApp group's replicas that the requester may open (Whatsapp::Groups::Replicas, #1128).
#
# `show` lists the replicas in the account's other inboxes, for the "Also in" links of the
# conversation the dashboard has open, or, with `consolidated`, every visible replica with its state,
# for the panel of the group's consolidated view (Whatsapp::Groups::Consolidation, #1131). Empty for
# any conversation that is not a group replica.
#
# `seen` marks every visible replica as seen, which is what opening the consolidated view does.
class Api::V1::Accounts::Conversations::GroupReplicasController < Api::V1::Accounts::Conversations::BaseController
  def show
    return render json: { replicas: consolidated_replicas } if consolidated?

    replicas = Whatsapp::Groups::Replicas.siblings(@conversation, pundit_user).map do |sibling|
      { id: sibling.display_id, inbox_id: sibling.inbox_id, inbox_name: sibling.inbox.name }
    end
    render json: { replicas: replicas }
  end

  def seen
    Whatsapp::Groups::Consolidation.visible_replicas(@conversation, pundit_user).each { |replica| mark_seen(replica) }
    head :ok
  end

  private

  def consolidated?
    ActiveModel::Type::Boolean.new.cast(params[:consolidated])
  end

  def consolidated_replicas
    replicas = Whatsapp::Groups::Consolidation.visible_replicas(@conversation, pundit_user)
    ActiveRecord::Associations::Preloader.new(records: replicas, associations: [:inbox, :assignee, :ai_assignee, :contact_inbox]).call
    replicas.map { |replica| replica_state(replica) }
  end

  def replica_state(replica)
    {
      id: replica.display_id, inbox_id: replica.inbox_id, inbox_name: replica.inbox.name,
      status: replica.status, last_activity_at: replica.last_activity_at.to_i,
      assignee: replica.assignee && { id: replica.assignee.id, name: replica.assignee.available_name },
      # An agent bot or an assistant holding a pending replica locks the reply while it is picked under
      # "Send as", as it does in the replica itself (#1158).
      assignee_type: replica.assignee_type,
      # That bot or assistant, for the panel to name who is answering.
      ai_assignee: replica.ai_assignee && { id: replica.ai_assignee.id, name: replica.ai_assignee.name },
      # The watermark a later conversation event is ordered against, in the event's own precision
      # (Conversations::EventDataPresenter#push_timestamps).
      updated_at: replica.updated_at&.floor(6).to_f,
      reply_open: Whatsapp::Groups::Replicas.reply_open?(replica),
      # Why it cannot be answered, for the notice the view shows while it is picked under "Send as".
      group_reply_reason: Whatsapp::Groups::ReplyNotice.reason_for(replica)
    }
  end

  # What opening a conversation does (Api::V1::Accounts::ConversationsController#update_last_seen),
  # for one replica, without its hourly throttle: the person just read the group.
  def mark_seen(replica)
    Notification::MarkConversationReadService.new(user: Current.user, account: Current.account, conversation: replica).perform
    assignee = replica.assignee_id.present? && replica.assignee_id == Current.user.id
    if assignee
      Rails.configuration.dispatcher.dispatch(Events::Types::MESSAGES_READ, Time.zone.now, conversation: replica,
                                                                                           last_seen_at: replica.agent_last_seen_at)
    end

    now = Time.now.utc
    updates = { agent_last_seen_at: now }
    updates[:assignee_last_seen_at] = now if assignee
    replica.update_columns(updates) # rubocop:disable Rails/SkipsModelValidations
    ::Conversations::UnreadCounts::Notifier.new(replica).perform
    ::Conversations::UnreadCounts::FilteredCountInvalidator.new(Current.account).conversation_changed!
  end
end

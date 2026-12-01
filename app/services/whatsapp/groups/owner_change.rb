# Makes an inbox the owner of a WhatsApp group it is in: the group's conversation lives
# there from now on, and every member inbox files what it delivers into it
# (Whatsapp::Groups::Admission).
#
# The previous owner's conversations move with it, history and all, so the thread an agent
# was reading is the one that keeps going. A group nobody owned yet is synced once, since a
# hidden group was never given its roster.
class Whatsapp::Groups::OwnerChange
  class NotAGroup < StandardError; end
  # The inbox's number is no longer in the group, so it could not reply there.
  class NotAMember < StandardError; end

  attr_reader :contact_inbox

  # `contact_inbox` is the group contact's row in the inbox that becomes the owner.
  def initialize(contact_inbox:)
    @contact_inbox = contact_inbox
  end

  def perform
    raise NotAGroup, "contact ##{group_contact.id} is not a group" unless group_contact.group_type_group?

    outcome = Whatsapp::Groups::Admission.under_current_owner(group_contact) { |previous| change_owner(previous) }
    return contact_inbox if outcome.nil?

    previous, moved = outcome
    sync_roster if previous.nil?
    announce(previous, moved)
    contact_inbox
  end

  private

  def group_contact = contact_inbox.contact
  def inbox = contact_inbox.inbox

  # Called with the owner's chat lock held, which its own deliveries and every relay into it
  # hold while they file (Admission#with_lock), so none of them writes into the old inbox
  # after its threads have moved. Membership is checked here too, under the lock.
  def change_owner(previous)
    contact_inbox.reload
    raise NotAMember, "inbox ##{inbox.id} has left the group" if contact_inbox.group_left?
    return if contact_inbox.group_owner?

    group_contact.with_lock do
      raise Whatsapp::Groups::Admission::OwnerMoved unless contact_inbox.group_owner_elsewhere&.id == previous&.id

      previous&.update!(group_role: :hidden)
      contact_inbox.update!(group_role: :owner, group_filed_since: filed_since(previous))
      [previous, previous ? move_conversations(previous) : []]
    end
  end

  # A group nobody owned was hidden until now, and what it sent meanwhile is not kept: from
  # this instant on (Admission#admits_history_at?). A move keeps the boundary it had.
  def filed_since(previous)
    previous ? previous.group_filed_since : Time.current
  end

  def move_conversations(previous)
    previous.conversations.to_a.each do |conversation|
      conversation.update!(inbox_id: inbox.id, contact_inbox_id: contact_inbox.id, assignee_id: kept_assignee(conversation),
                           **kept_bot(conversation))
      conversation.messages.update_all(inbox_id: inbox.id) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  # The new inbox's agents get the thread, and the old inbox's agents, who can no longer
  # open it, get it too, already pointing at its new inbox, so their lists drop it.
  def announce(previous, moved)
    moved.each do |conversation|
      conversation.dispatch_conversation_updated_event
      tokens = previous.inbox.members.pluck(:pubsub_token)
      next if tokens.empty?

      ::ActionCableBroadcastJob.perform_later(tokens, Events::Types::CONVERSATION_UPDATED,
                                              conversation.push_event_data.merge(account_id: conversation.account_id))
    end
  end

  # A bot assigned in the old inbox keeps the thread only if it serves the new one too, or
  # every later message would still go to a bot this inbox does not use.
  def kept_bot(conversation)
    return {} if conversation.assignee_agent_bot_id.nil?
    return {} if conversation.ai_assignee_type == 'AgentBot' && inbox.agent_bot&.id == conversation.assignee_agent_bot_id

    { assignee_agent_bot_id: nil, ai_assignee_type: nil }
  end

  # Whoever was assigned keeps the thread only if they can see it in its new inbox.
  def kept_assignee(conversation)
    assignee_id = conversation.assignee_id
    return if assignee_id.nil?

    assignee_id if inbox.inbox_members.exists?(user_id: assignee_id) || inbox.account.administrators.exists?(id: assignee_id)
  end

  def sync_roster
    return if group_contact.additional_attributes&.dig('group_last_synced_at').present?

    Contacts::SyncGroupJob.perform_later(group_contact, channel: inbox.channel)
  end
end

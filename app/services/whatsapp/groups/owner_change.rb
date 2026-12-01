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
    raise NotAMember, "inbox ##{inbox.id} has left the group" if contact_inbox.group_left?
    return contact_inbox if contact_inbox.group_owner?

    previous = contact_inbox.group_owner_elsewhere
    # Under the previous owner's chat lock, which its own deliveries and every relay into it
    # hold while they file (Admission#with_lock): none of them writes into the old inbox
    # after its threads have moved.
    moved = with_previous_owner_lock(previous) { change_owner }
    sync_roster if previous.nil?
    moved.each(&:dispatch_conversation_updated_event)
    contact_inbox
  end

  private

  def group_contact = contact_inbox.contact
  def inbox = contact_inbox.inbox

  def with_previous_owner_lock(previous, &)
    return yield if previous.nil?

    Whatsapp::Groups::Admission.with_owner_lock(previous, group_contact, &)
  end

  # Answers the conversations it moved, which are announced once the change is committed.
  def change_owner
    group_contact.with_lock do
      previous = contact_inbox.group_owner_elsewhere
      previous&.update!(group_role: :hidden)
      contact_inbox.update!(group_role: :owner)
      mark_filed_since if previous.nil?
      previous ? move_conversations(previous) : []
    end
  end

  # A group nobody owned was hidden until now, and what it sent meanwhile is not kept: a
  # history import that brings it later stops at this instant (Admission#admits_history_at?).
  def mark_filed_since
    group_contact.merge_json_column!(:additional_attributes, merge: { Whatsapp::Groups::Admission::FILED_SINCE => Time.current.to_i })
  end

  def move_conversations(previous)
    previous.conversations.to_a.each do |conversation|
      conversation.update!(inbox_id: inbox.id, contact_inbox_id: contact_inbox.id, assignee_id: kept_assignee(conversation),
                           **kept_bot(conversation))
      conversation.messages.update_all(inbox_id: inbox.id) # rubocop:disable Rails/SkipsModelValidations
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

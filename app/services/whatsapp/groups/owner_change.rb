# Makes an inbox the owner of a WhatsApp group it is in: the group's conversation lives
# there from now on, and every member inbox files what it delivers into it
# (Whatsapp::Groups::Admission).
#
# The previous owner's conversations move with it, history and all, so the thread an agent
# was reading is the one that keeps going. A group nobody owned yet is synced once, since a
# hidden group was never given its roster.
class Whatsapp::Groups::OwnerChange
  class NotAGroup < StandardError; end

  attr_reader :contact_inbox

  # `contact_inbox` is the group contact's row in the inbox that becomes the owner.
  def initialize(contact_inbox:)
    @contact_inbox = contact_inbox
  end

  def perform
    raise NotAGroup, "contact ##{group_contact.id} is not a group" unless group_contact.group_type_group?
    return contact_inbox if contact_inbox.group_owner?

    previous = nil
    group_contact.with_lock do
      previous = contact_inbox.group_owner_elsewhere
      previous&.update!(group_role: :hidden)
      contact_inbox.update!(group_role: :owner)
      move_conversations(previous) if previous
    end
    sync_roster if previous.nil?
    contact_inbox
  end

  private

  def group_contact = contact_inbox.contact
  def inbox = contact_inbox.inbox

  def move_conversations(previous)
    previous.conversations.find_each do |conversation|
      conversation.update!(inbox_id: inbox.id, contact_inbox_id: contact_inbox.id, assignee_id: kept_assignee(conversation))
      conversation.messages.update_all(inbox_id: inbox.id) # rubocop:disable Rails/SkipsModelValidations
    end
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

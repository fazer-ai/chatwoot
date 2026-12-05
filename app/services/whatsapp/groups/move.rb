# Moves a WhatsApp group's conversation to another inbox the group is on in, when the inbox that
# kept it is turned off (Whatsapp::Groups::Disable) or when the group is turned back on in an
# inbox after being off everywhere (Whatsapp::Groups::Enable). The same conversation, with its
# whole history: nothing is resolved and nothing new is opened. Messages carry their inbox too,
# for the searches that filter by it, and what was sent keeps the number it went out through.
#
# The assignee stays while they can still see the conversation through an inbox the group is on
# in (GroupAudience), and otherwise it is left unassigned.
#
# Runs under the group contact's row lock, inside Whatsapp::Groups::Disable.quietly: no
# automation or webhook takes the move for a change of inbox an agent made.
class Whatsapp::Groups::Move
  attr_reader :group_contact, :destination

  # `destination` is the group's row in the inbox the conversation moves to, already its owner.
  def initialize(group_contact:, destination:)
    @group_contact = group_contact
    @destination = destination
  end

  # The moved conversations with what changed, for Whatsapp::Groups::AudienceChange.
  def perform
    conversations.map { |conversation| move(conversation) }
  end

  private

  def conversations
    rows = ContactInbox.where(contact_id: group_contact.id).where.not(id: destination.id).select(:id)
    group_contact.conversations.where(contact_inbox_id: rows).order(:id).to_a
  end

  def move(conversation)
    changes = { 'inbox_id' => [conversation.inbox_id, destination.inbox_id] }
    unless keeps_assignee?(conversation)
      changes['assignee_id'] = [conversation.assignee_id, nil]
      conversation.assignee_id = nil
    end
    keep_sending_number(conversation)
    conversation.update!(inbox_id: destination.inbox_id, contact_inbox_id: destination.id)
    conversation.messages.update_all(inbox_id: destination.inbox_id) # rubocop:disable Rails/SkipsModelValidations
    [conversation, changes]
  end

  # What went out through the inbox it leaves names that inbox from now on, so each message keeps
  # the number it was sent from (the dashboard places it by that number).
  def keep_sending_number(conversation)
    conversation.messages.where(message_type: :outgoing, private: false, sent_via_inbox_id: nil)
                .update_all(sent_via_inbox_id: conversation.inbox_id) # rubocop:disable Rails/SkipsModelValidations
  end

  def keeps_assignee?(conversation)
    assignee_id = conversation.assignee_id
    return true if assignee_id.nil?
    return true if AccountUser.exists?(account_id: conversation.account_id, user_id: assignee_id, role: :administrator)

    InboxMember.exists?(user_id: assignee_id, inbox_id: enabled_inbox_ids)
  end

  def enabled_inbox_ids
    @enabled_inbox_ids ||= ContactInbox.group_enabled.where(contact_id: group_contact.id).pluck(:inbox_id)
  end
end

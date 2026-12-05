# Moves a WhatsApp group's conversation to another inbox the group is on in, when the inbox that
# kept it is turned off (Whatsapp::Groups::Disable) or when the group is turned back on in an
# inbox after being off everywhere (Whatsapp::Groups::Enable). The same conversation, with its
# whole history: nothing is resolved and nothing new is opened. Messages carry their inbox too,
# for the searches that filter by it, and what was sent keeps the number it went out through
# (Message#name_group_sending_number).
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

  # The group's own thread only: an ordinary conversation the group contact has in another inbox
  # (an API inbox's) stays where it is.
  def conversations
    rows = ContactInbox.where(contact_id: group_contact.id).where.not(id: destination.id).select(:id)
    group_contact.conversations.group_type_group.where(contact_inbox_id: rows).order(:id).to_a
  end

  def move(conversation)
    changes = { 'inbox_id' => [conversation.inbox_id, destination.inbox_id] }
    unless keeps_assignee?(conversation)
      changes['assignee_id'] = [conversation.assignee_id, nil]
      conversation.assignee_id = nil
    end
    stamp_receiving_inbox(conversation)
    conversation.update!(inbox_id: destination.inbox_id, contact_inbox_id: destination.id)
    conversation.messages.update_all(inbox_id: destination.inbox_id) # rubocop:disable Rails/SkipsModelValidations
    [conversation, changes]
  end

  # What the old inbox received stays its delivery, so the inbox the conversation moves to does
  # not read it as proof it was connected (Whatsapp::Session::Inbound::Coverage). Stamped as a
  # relay from the old inbox, which is what it is from the new one's side. What was sent already
  # names its number (Message#name_group_sending_number).
  def stamp_receiving_inbox(conversation)
    key = Whatsapp::Groups::Admission::DELIVERED_BY
    document = "((content_attributes #>> '{}')::jsonb)"
    stamped = ActiveRecord::Base.sanitize_sql_array(
      ["to_json((COALESCE(#{document}, '{}'::jsonb) || jsonb_build_object(?, ?))::text)", key, conversation.inbox_id]
    )
    conversation.messages.where(sent_via_inbox_id: nil).where.not(source_id: nil)
                .where("#{document} ->> ? IS NULL", key)
                .update_all("content_attributes = #{stamped}") # rubocop:disable Rails/SkipsModelValidations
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

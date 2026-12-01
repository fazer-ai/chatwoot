# Hides a WhatsApp group in every inbox: its conversations are resolved and nothing it sends
# is filed again until an inbox is made its owner (Whatsapp::Groups::Admission). What arrives
# while it is hidden is not kept.
class Whatsapp::Groups::Hide
  OPEN_STATUSES = %i[open pending snoozed].freeze

  attr_reader :group_contact

  def initialize(group_contact:)
    @group_contact = group_contact
  end

  def perform
    owner = ContactInbox.where(contact_id: group_contact.id).group_owner.first
    with_owner_lock(owner) do
      group_contact.with_lock do
        ContactInbox.where(contact_id: group_contact.id).group_owner.find_each { |row| row.update!(group_role: :hidden) }
      end
    end
    group_contact.conversations.where(status: OPEN_STATUSES).find_each { |conversation| self.class.retire(conversation) }
    group_contact
  end

  # Resolved without the side effects of an agent resolving it: a CSAT survey or a
  # resolution automation would write to the group, which is what hiding it is meant to
  # stop. Open dashboards are still told.
  def self.retire(conversation, announce: true)
    conversation.update_columns(status: Conversation.statuses[:resolved], updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    conversation.dispatch_conversation_updated_event if announce
  end

  private

  # The owner's chat lock, which every delivery filing into it holds (Admission#with_lock),
  # so nothing is filed after the group is hidden.
  def with_owner_lock(owner, &)
    return yield if owner.nil?

    Whatsapp::Groups::Admission.with_owner_lock(owner, group_contact, &)
  end
end

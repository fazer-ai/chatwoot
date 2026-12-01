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
    group_contact.with_lock do
      ContactInbox.where(contact_id: group_contact.id).group_owner.find_each { |row| row.update!(group_role: :hidden) }
    end
    group_contact.conversations.where(status: OPEN_STATUSES).find_each { |conversation| conversation.update!(status: :resolved) }
    group_contact
  end
end

# Hides a WhatsApp group in every inbox: its conversations are resolved and nothing it sends
# is filed again until an inbox is made its owner (Whatsapp::Groups::Admission). What arrives
# while it is hidden is not kept.
class Whatsapp::Groups::Hide
  OPEN_STATUSES = %i[open pending snoozed].freeze

  attr_reader :group_contact

  # `expected_owner`, when given, is the row the caller saw as the owner: hiding from an
  # inbox's Groups tab hides the group that inbox shows, and does nothing once another
  # administrator has moved it elsewhere.
  def initialize(group_contact:, expected_owner: nil)
    @group_contact = group_contact
    @expected_owner = expected_owner
  end

  # The role change and the resolution of the group's threads are one transaction, under
  # the owner's chat lock: a delivery that waited on it files nothing, and an owner picked
  # right after cannot have a fresh thread resolved by this.
  def perform
    retired = self.class.quietly(announce: true) do
      Whatsapp::Groups::Admission.under_current_owner(group_contact) { |owner| hide_and_retire(owner) }
    end
    self.class.refresh_unread_counts(retired)
    group_contact
  end

  # Resolving a group's thread here is not an agent resolving it: a CSAT survey or a
  # resolution automation would write to the group, which hiding it is meant to stop. So the
  # write runs as Import::SilentWrite, which keeps everything aimed at the world (automations,
  # CSAT, webhooks, notifications) from running and, with `announce`, still pushes the
  # change to open dashboards. What resolving does inside the app (unpinning) still runs.
  def self.quietly(announce:, &)
    Import::SilentWrite.wrap(announce: announce, &)
  end

  def self.retire(conversation)
    conversation.update!(status: :resolved)
  end

  # The cached open counts are kept by a listener the silenced write does not reach.
  def self.refresh_unread_counts(conversations)
    listener = Conversations::UnreadCounts::Listener.instance
    conversations.each do |conversation|
      event = Events::Base.new(Events::Types::CONVERSATION_STATUS_CHANGED, Time.zone.now,
                               conversation: conversation, changed_attributes: { 'status' => %w[open resolved] })
      listener.conversation_status_changed(event)
    end
  end

  private

  # `owner` is the one whose chat lock is held. Another one appearing before the contact row
  # lock (an activation of a group that had none) is retried under its lock.
  def hide_and_retire(owner)
    group_contact.with_lock do
      Whatsapp::Groups::Admission.ensure_owner!(group_contact, owner)
      next [] if @expected_owner && owner&.id != @expected_owner.id

      # Every member inbox goes back to hidden, a reply inbox included: a hidden group has no
      # conversation to send from.
      ContactInbox.where(contact_id: group_contact.id).where.not(group_role: :hidden).find_each { |row| row.update!(group_role: :hidden) }
      # An administrator's choice: no thread reopened later makes the group adopt an owner again.
      # On the memberships, which only the server writes, not on the editable contact.
      ContactInbox.where(contact_id: group_contact.id).update_all(group_hidden_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
      group_contact.conversations.where(status: OPEN_STATUSES).to_a.each { |conversation| self.class.retire(conversation) }
    end
  end
end

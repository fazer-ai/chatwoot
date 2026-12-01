# Makes an inbox the owner of a WhatsApp group it is in: from now on every member inbox
# files what the group sends into a conversation there (Whatsapp::Groups::Admission).
#
# Nothing moves. The previous owner's open thread is closed with a private note naming the
# new owner, and keeps its history where it is; the group's next message opens a
# conversation in the new owner, as it would for a group that was just shown. A group nobody
# owned yet is synced once, since a hidden group was never given its roster.
class Whatsapp::Groups::OwnerChange
  class NotAGroup < StandardError; end
  # The inbox's number is no longer in the group, so it could not reply there.
  class NotAMember < StandardError; end

  OPEN_STATUSES = %i[open pending snoozed].freeze

  attr_reader :contact_inbox

  # `contact_inbox` is the group contact's row in the inbox that becomes the owner.
  def initialize(contact_inbox:)
    @contact_inbox = contact_inbox
  end

  def perform
    raise NotAGroup, "contact ##{group_contact.id} is not a group" unless group_contact.group_type_group?
    # A session inbox converted to Cloud keeps its rows, and could neither receive the group
    # nor reply there: refused like a non-member.
    raise NotAMember, "inbox ##{inbox.id} does not handle groups" unless Whatsapp::Groups::Admission.handles_groups?(inbox)

    outcome = Whatsapp::Groups::Hide.quietly(announce: true) do
      Whatsapp::Groups::Admission.under_current_owner(group_contact) { |previous| change_owner(previous) }
    end
    return contact_inbox if outcome.nil?

    previous, retired = outcome
    Whatsapp::Groups::Hide.refresh_unread_counts(retired)
    sync_roster if previous.nil?
    contact_inbox
  end

  private

  def group_contact = contact_inbox.contact
  def inbox = contact_inbox.inbox

  # Called with the owner's chat lock held, which its own deliveries and every relay into it
  # hold while they file (Admission#with_lock), so none of them writes into the old thread
  # after it was closed. Membership is checked here too, under the lock.
  #
  # A group that was filed until now keeps its boundary, so a message sent before the change
  # and delivered after it is still filed once, in the new owner (one already in the old
  # thread is not filed again, Admission#filed_in_retired_thread?). A group nothing was filed
  # for until now starts filing at this instant.
  def change_owner(previous)
    group_contact.with_lock do
      # The destination's row is locked with the role change, so a leave reported for it
      # either lands before this check or after the promotion, never in between.
      contact_inbox.lock!
      raise NotAMember, "inbox ##{inbox.id} has left the group" if contact_inbox.group_left?
      next if contact_inbox.group_owner?

      Whatsapp::Groups::Admission.ensure_owner!(group_contact, previous)
      previous&.update!(group_role: :hidden)
      contact_inbox.update!(group_role: :owner, group_filed_since: filed_since(previous))
      [previous, retire_other_threads]
    end
  end

  def filed_since(previous)
    filing = previous.present? && !previous.group_left? && Whatsapp::Groups::Admission.handles_groups?(previous.inbox)
    filing ? previous.group_filed_since : Time.current
  end

  # Every open thread of the group outside the new owner, with a private note that never
  # reaches WhatsApp, resolved quietly as hiding a group does (Whatsapp::Groups::Hide.retire).
  def retire_other_threads
    group_contact.conversations.where.not(inbox_id: inbox.id).where(status: OPEN_STATUSES).to_a.each do |conversation|
      conversation.messages.create!(account_id: conversation.account_id, inbox_id: conversation.inbox_id,
                                    message_type: :outgoing, private: true, content: note(conversation))
      Whatsapp::Groups::Hide.retire(conversation)
    end
  end

  def note(conversation)
    I18n.with_locale(conversation.account.locale || I18n.default_locale) do
      # Without the new inbox's name: agents of this inbox may not be allowed to see it.
      I18n.t('conversations.groups.owner_changed')
    end
  end

  def sync_roster
    return unless Whatsapp::Session::Registry.groups_enabled?
    return if group_contact.additional_attributes&.dig('group_last_synced_at').present?

    Contacts::SyncGroupJob.perform_later(group_contact, channel: inbox.channel, reroute: true)
  end
end

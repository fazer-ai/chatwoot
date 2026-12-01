# Gives every WhatsApp group that already has conversations an owner, for the deploy that
# makes groups hidden by default (Whatsapp::Groups::Admission). Without it every group an
# installation was already filing would go quiet on deploy.
#
# A group with conversations in a single inbox is owned there, and nothing about it changes.
# A group with conversations in several inboxes is owned by the inbox whose conversation saw
# the latest activity; the open conversations in the other inboxes are resolved with a
# private note pointing to the owner's, and keep their history where it is.
class Whatsapp::Groups::OwnerBackfill
  OPEN_STATUSES = %i[open pending snoozed].freeze

  def perform
    Contact.where(group_type: :group).where(id: Conversation.select(:contact_id)).find_each do |group_contact|
      backfill(group_contact)
    end
  end

  # The same rule at run time, for a group that has no owner and an open thread: a worker from
  # the release before owners existed can still open one after the migration ran, while the
  # deploy rolls. Only open threads count, so a group an administrator hid (which resolves its
  # threads) stays hidden. Answers the owner row, or nil.
  def self.adopt(group_contact)
    return if group_contact.blocked?
    return unless group_contact.conversations.exists?(status: OPEN_STATUSES)

    new.backfill(group_contact, open_only: true)
    ContactInbox.where(contact_id: group_contact.id).group_owner.first
  end

  # The membership `adopt` would make the owner, read only: a reply from the thread an older
  # worker opened is allowed before the group's next message adopts it. Asked of a group with
  # no owner, by Whatsapp::Groups::Admission.replies_through?, which serializes every thread.
  def self.candidate(group_contact)
    return if group_contact.blocked?
    return if ContactInbox.where(contact_id: group_contact.id).group_owner.exists?

    new.send(:latest_member_conversation, group_contact, open_only: true)&.contact_inbox
  end

  def backfill(group_contact, open_only: false)
    return if ContactInbox.where(contact_id: group_contact.id).group_owner.exists?

    latest = latest_member_conversation(group_contact, open_only: open_only)
    return if latest.nil?

    # Consolidating history must not reach the live group: the note and the resolution are
    # written as Import::SilentWrite, so no automation, CSAT survey or webhook runs for them.
    # Under the group contact's row lock, which every change of owner takes, and read again
    # there: two deliveries adopting at once settle on one owner.
    retired = Whatsapp::Groups::Hide.quietly(announce: false) do
      group_contact.with_lock do
        next [] if ContactInbox.where(contact_id: group_contact.id).group_owner.exists?

        latest.contact_inbox.update!(group_role: :owner)
        retire_other_threads(group_contact, latest)
      end
    end
    Whatsapp::Groups::Hide.refresh_unread_counts(retired)
  end

  private

  # The most recently active thread of an inbox whose number is still in the group and whose
  # provider handles groups: an inbox that left, or one converted to Cloud, could not reply
  # there. The legacy flag on the contact marks every inbox as gone at once.
  def latest_member_conversation(group_contact, open_only: false)
    return if group_contact.additional_attributes&.dig('group_left').present?

    members = ContactInbox.where(contact_id: group_contact.id, group_left_at: nil).includes(inbox: :channel)
    eligible = members.select { |row| Whatsapp::Groups::Admission.handles_groups?(row.inbox) }.map(&:id)
    threads = group_contact.conversations.where(contact_inbox_id: eligible)
    threads = threads.where(status: OPEN_STATUSES) if open_only
    threads.order(last_activity_at: :desc, id: :desc).first
  end

  def retire_other_threads(group_contact, latest)
    group_contact.conversations.where.not(inbox_id: latest.inbox_id).where(status: OPEN_STATUSES).to_a.each do |conversation|
      conversation.messages.create!(account_id: conversation.account_id, inbox_id: conversation.inbox_id,
                                    message_type: :outgoing, private: true, content: note(conversation, latest))
      Whatsapp::Groups::Hide.retire(conversation)
    end
  end

  def note(conversation, latest)
    I18n.with_locale(conversation.account.locale || I18n.default_locale) do
      I18n.t('conversations.groups.moved_to_owner', inbox_name: latest.inbox.name, conversation_id: latest.display_id)
    end
  end
end

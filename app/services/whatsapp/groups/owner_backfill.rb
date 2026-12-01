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

  def backfill(group_contact)
    return if ContactInbox.where(contact_id: group_contact.id).group_owner.exists?

    latest = group_contact.conversations.order(last_activity_at: :desc, id: :desc).first
    return if latest&.contact_inbox.nil?

    latest.contact_inbox.update!(group_role: :owner)
    retire_other_threads(group_contact, latest)
  end

  private

  def retire_other_threads(group_contact, latest)
    group_contact.conversations.where.not(inbox_id: latest.inbox_id).where(status: OPEN_STATUSES).find_each do |conversation|
      conversation.messages.create!(account_id: conversation.account_id, inbox_id: conversation.inbox_id,
                                    message_type: :outgoing, private: true, content: note(conversation, latest))
      conversation.update!(status: :resolved)
    end
  end

  def note(conversation, latest)
    I18n.with_locale(conversation.account.locale || I18n.default_locale) do
      I18n.t('conversations.groups.moved_to_owner', inbox_name: latest.inbox.name, conversation_id: latest.display_id)
    end
  end
end

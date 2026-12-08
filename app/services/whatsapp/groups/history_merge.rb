# Moves the history a WhatsApp group has in real inboxes into its one conversation in the account's
# system inbox (#1083). Before #1050 each inbox in a group filed it in a conversation of its own, and
# the upgrade left those behind, splitting each group's history in two.
#
# Every group conversation of a real WhatsApp inbox goes: into the group's conversation when it has
# one, else the most recently active of them becomes it. Messages are moved, not copied, so content,
# files, author, time, reactions and replies stay as they were, and every row that points at a
# message still does. The same WhatsApp message stored by several inboxes (the model before owners
# kept a copy per inbox) is kept once (Whatsapp::Groups::HistoryMerge::Duplicates). What
# a number of the account sent names that number (`sent_via_inbox_id`), as the group's conversation
# does since #1050, so it reads as sent and a retry, an edit, a revoke or a reaction leaves through
# it. That includes what one number wrote and another stored as a participant's message.
#
# The handling (labels, assignee, status, clocks) is carried by Whatsapp::Groups::HandlingMerge, and
# everything else that hangs off an old conversation by Whatsapp::Groups::HistoryMerge::Dependents.
# The real inbox keeps no group conversation: emptied, each is deleted, which takes it out of the
# inbox's list, counts and search. Returns the inboxes whose conversations were moved.
class Whatsapp::Groups::HistoryMerge
  attr_reader :group_contact

  def initialize(group_contact)
    @group_contact = group_contact
  end

  def perform
    return [] if threads_in_real_inboxes.none?

    system_row = Whatsapp::Groups::SystemInbox.row_for!(group_contact)
    # Under the group's lock, which every live delivery takes too, leased for as long as a history
    # import leases a chat: a big group's merge must not outlive the lock and race a delivery. One
    # transaction per group: a merge that fails half way leaves the old conversations as they were,
    # with their messages, assignee, labels and status, for the next run to merge whole.
    Whatsapp::Groups::SystemInbox.under_group_lock(group_contact, ttl: Whatsapp::Session::Inbound::Locks::IMPORT_CHAT_LOCK_TTL) do
      Conversation.transaction { merge(threads_in_real_inboxes.to_a, system_row) }
    end
  end

  private

  def threads_in_real_inboxes
    group_contact.conversations.group_type_group
                 .where(inbox_id: Inbox.where(channel_type: 'Channel::Whatsapp', whatsapp_groups_system: false).select(:id))
                 .includes(:inbox).order(:last_activity_at, :id)
  end

  def merge(sources, system_row)
    return [] if sources.empty?

    # The one ConversationFinder files the group's next message in.
    target = group_contact.conversations.where(inbox_id: system_row.inbox_id).order(:id).last
    # Read before a promotion moves one of them out of its inbox.
    origins = sources.to_h { |source| [source.id, source.inbox] }
    target ||= promote(sources.last, system_row)
    sources.each { |source| move(source, target, origins.fetch(source.id)) }
    consolidate(target, sources - [target], origins)
    origins.values.map(&:id).uniq
  end

  # Copies first, so the handling reads the history as kept. Emptied, the old conversations go.
  def consolidate(target, others, origins)
    Whatsapp::Groups::HistoryMerge::Duplicates.new(target).perform
    Whatsapp::Groups::HandlingMerge.new(target: target, others: others).perform
    Whatsapp::Groups::HistoryMerge::Dependents.new(target: target, origins: origins).perform
    others.each { |source| source.reload.destroy! }
  end

  # The newest thread becomes the group's conversation, as it is: status, assignee, labels and link.
  def promote(conversation, system_row)
    conversation.update_columns(inbox_id: system_row.inbox_id, contact_inbox_id: system_row.id) # rubocop:disable Rails/SkipsModelValidations
    conversation
  end

  # rubocop:disable Rails/SkipsModelValidations
  def move(source, target, origin)
    messages = Message.where(conversation_id: source.id)
    mark_account_authors(messages, origin)
    messages.where(message_type: :outgoing, private: false, sent_via_inbox_id: nil).update_all(sent_via_inbox_id: origin.id)
    messages.update_all(conversation_id: target.id, inbox_id: target.inbox_id)
  end

  # What another number of the account wrote reached this inbox as a participant's message: it is
  # stored as the group's conversation stores it, as sent through that number.
  def mark_account_authors(messages, origin)
    incoming = messages.incoming.where(sender_type: 'Contact')
    # Only who wrote it is asked, which reads the group and the account's numbers, not this row.
    admission = Whatsapp::Groups::Admission.new(inbox: origin, group_contact_inbox: ContactInbox.new(contact: group_contact, inbox: origin))
    Contact.where(id: incoming.reorder(nil).select(:sender_id)).find_each do |sender|
      author = admission.account_author(sender, from_me: false)
      next if author.nil?

      incoming.where(sender_id: sender.id).update_all(message_type: Message.message_types[:outgoing], sender_type: nil, sender_id: nil,
                                                      sent_via_inbox_id: author.id)
    end
  end
  # rubocop:enable Rails/SkipsModelValidations
end

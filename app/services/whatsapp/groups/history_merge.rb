# Moves the history a WhatsApp group has in real inboxes into its one conversation in the account's
# system inbox (#1083). Before #1050 each inbox in a group filed it in a conversation of its own, and
# the upgrade left those behind, splitting each group's history in two.
#
# Every group conversation of a real WhatsApp inbox goes: into the group's conversation when it has
# one, else the most recently active of them becomes it. Messages are moved, not copied, so content,
# files, author, time, reactions and replies stay as they were, and every row that points at a
# message still does. The same WhatsApp message stored by several inboxes (the model before owners
# kept a copy per inbox) is kept once: the copy a number of the account sent, else the oldest. What
# a number of the account sent names that number (`sent_via_inbox_id`), as the group's conversation
# does since #1050, so it reads as sent and a retry, an edit, a revoke or a reaction leaves through
# it; that includes what one number wrote and another stored as a participant's message.
#
# The real inbox keeps no group conversation: emptied, each is deleted, which takes it out of the
# inbox's list, counts and search. Returns the inboxes whose conversations were moved.
class Whatsapp::Groups::HistoryMerge
  attr_reader :group_contact

  def initialize(group_contact)
    @group_contact = group_contact
  end

  def perform
    sources = threads_in_real_inboxes
    return [] if sources.empty?

    system_row = Whatsapp::Groups::SystemInbox.row_for!(group_contact)
    Whatsapp::Groups::SystemInbox.under_group_lock(group_contact) do
      Conversation.transaction { merge(sources, system_row) }
    end
    sources.map(&:inbox_id).uniq
  end

  private

  def threads_in_real_inboxes
    group_contact.conversations.group_type_group
                 .where(inbox_id: Inbox.where(channel_type: 'Channel::Whatsapp', whatsapp_groups_system: false).select(:id))
                 .includes(:inbox).order(:last_activity_at, :id).to_a
  end

  def merge(sources, system_row)
    # The one ConversationFinder files the group's next message in.
    target = group_contact.conversations.where(inbox_id: system_row.inbox_id).order(:id).last
    # Read before a promotion moves one of them out of its inbox.
    origins = sources.to_h { |source| [source.id, source.inbox] }
    target ||= promote(sources.last, system_row)
    sources.each { |source| move(source, target, origins.fetch(source.id)) }
    replaced = drop_duplicates(target)
    repoint_replies(target, replaced)
    (sources - [target]).each { |source| source.reload.destroy! }
  end

  # The newest thread becomes the group's conversation, as it is: status, assignee, labels and link.
  def promote(conversation, system_row)
    conversation.update_columns(inbox_id: system_row.inbox_id, contact_inbox_id: system_row.id) # rubocop:disable Rails/SkipsModelValidations
    conversation
  end

  # rubocop:disable Rails/SkipsModelValidations
  def move(source, target, origin)
    inbox_id = origin.id
    messages = Message.where(conversation_id: source.id)
    mark_account_authors(messages, origin)
    messages.where(message_type: :outgoing, private: false, sent_via_inbox_id: nil).update_all(sent_via_inbox_id: inbox_id)
    messages.update_all(conversation_id: target.id, inbox_id: target.inbox_id)

    [ScheduledMessage, RecurringScheduledMessage].each do |model|
      scheduled = model.where(conversation_id: source.id)
      scheduled.where(sent_via_inbox_id: nil).update_all(sent_via_inbox_id: inbox_id)
      scheduled.update_all(conversation_id: target.id, inbox_id: target.inbox_id)
    end
    ReportingEvent.where(conversation_id: source.id).update_all(conversation_id: target.id) unless source.id == target.id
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

  # Returns { dropped copy id => kept copy id }.
  def drop_duplicates(target)
    messages = Message.where(conversation_id: target.id).reorder(nil)
    source_ids = messages.where.not(source_id: [nil, '']).group(:source_id).having('COUNT(*) > 1').pluck(:source_id)
    replaced = {}
    source_ids.each_slice(500) do |slice|
      messages.where(source_id: slice).group_by(&:source_id).each_value do |copies|
        kept = copies.min_by { |copy| [copy.outgoing? ? 0 : 1, copy.id] }
        (copies - [kept]).each { |copy| replaced[copy.id] = kept.id }
      end
    end
    discard(replaced.keys)
    replaced
  end

  # A spare copy holds nothing the kept one does not. The few with a file or a survey answer go
  # through destroy, which cleans those up; the rest are deleted in bulk, since a group's history
  # can hold tens of thousands of them and one destroy each takes minutes inside the deploy.
  def discard(ids)
    ids.each_slice(1000) do |slice|
      heavy = Attachment.where(message_id: slice).distinct.pluck(:message_id) | CsatSurveyResponse.where(message_id: slice).pluck(:message_id)
      Message.where(id: heavy).find_each(&:destroy!)
      Notification.where(primary_actor_type: 'Message', primary_actor_id: slice - heavy).delete_all
      Message.where(id: slice - heavy).delete_all
    end
  end

  # A reply quoting a dropped copy quotes the one kept.
  def repoint_replies(target, replaced)
    return if replaced.empty?

    Message.where(conversation_id: target.id)
           .where("(content_attributes#>>'{}')::jsonb->>'in_reply_to' IN (?)", replaced.keys.map(&:to_s)).find_each do |reply|
      attributes = reply.content_attributes.to_h.merge('in_reply_to' => replaced.fetch(reply.content_attributes['in_reply_to'].to_i))
      reply.update_columns(content_attributes: attributes) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end

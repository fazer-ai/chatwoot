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
# The handling (labels, assignee, status, clocks, Kanban task) is carried by
# Whatsapp::Groups::HandlingMerge, and everything else that hangs off an old conversation by
# Whatsapp::Groups::HistoryMerge::Dependents. The real inbox keeps no group conversation: emptied,
# each is deleted, which takes it out of the inbox's list, counts and search.
#
# Except for the private notes of an inbox the group is not on in (turned off there by hand, or the
# number left): the group's conversation is seen through the inboxes it is on in, and those notes
# were written for this inbox's agents only. They stay in the old conversation, which stays in its
# inbox with nothing but them, and a later run leaves it there.
#
# A received message names the inbox it was moved from as the one that delivered it
# (`group_delivered_by_inbox_id`), as a live delivery into the group's conversation does: a file of
# it that has not come yet is fetched through that inbox's session, the only one its reference means
# something to, and a pending file of its history is drained with that inbox's
# (Message.history_media_of).
#
# Returns the inboxes whose conversations were moved.
class Whatsapp::Groups::HistoryMerge
  attr_reader :group_contact

  def initialize(group_contact)
    @group_contact = group_contact
  end

  def perform
    return [] if sources.none?

    system_row = Whatsapp::Groups::SystemInbox.row_for!(group_contact)
    # Under the group's lock, which every live delivery takes too, leased for as long as a history
    # import leases a chat: a big group's merge must not outlive the lock and race a delivery. One
    # transaction per group: a merge that fails half way leaves the old conversations as they were,
    # with their messages, assignee, labels and status, for the next run to merge whole.
    Whatsapp::Groups::SystemInbox.under_group_lock(group_contact, ttl: Whatsapp::Session::Inbound::Locks::IMPORT_CHAT_LOCK_TTL) do
      Conversation.transaction { merge(sources, system_row) }
    end
  end

  private

  # The group's conversations in real inboxes, but for one that only holds the notes of an inbox
  # the group is off in, which a run before this one left there.
  def sources
    threads = group_contact.conversations.group_type_group
                           .where(inbox_id: Inbox.where(channel_type: 'Channel::Whatsapp', whatsapp_groups_system: false).select(:id))
                           .includes(:inbox).order(:last_activity_at, :id).to_a
    only_notes = Message.where(conversation_id: threads.map(&:id)).reorder(nil).group(:conversation_id).having('BOOL_AND(private)')
                        .pluck(:conversation_id)
    threads.reject { |thread| only_notes.include?(thread.id) && !on?(thread.inbox_id) }
  end

  # On as GroupAudience counts it: turned on, and the number still in the group.
  def on?(inbox_id) = on_inbox_ids.include?(inbox_id)

  def on_inbox_ids
    @on_inbox_ids ||= ContactInbox.where(contact_id: group_contact.id, group_enabled: true, group_left_at: nil).pluck(:inbox_id)
  end

  def merge(sources, system_row)
    return [] if sources.empty?

    # Read before a promotion moves one of them out of its inbox.
    origins = sources.to_h { |source| [source.id, source.inbox] }
    target = target_for(sources, system_row)
    sources.each { |source| move(source, target, origins.fetch(source.id), keep_notes: notes_stay?(source, target, origins)) }
    kept_with_notes = (sources - [target]).select { |source| Message.exists?(conversation_id: source.id) }
    consolidate(target, sources - [target] - kept_with_notes, origins.except(*kept_with_notes.map(&:id)))
    origins.values.map(&:id).uniq
  end

  def notes_stay?(source, target, origins) = source != target && !on?(origins.fetch(source.id).id)

  # The one ConversationFinder files the group's next message in, else the newest thread of an inbox
  # the group is on in, promoted. With none, a new one is opened, as the group's next message would
  # open it, so the notes of an inbox the group is off in stay there. Only when the group is on in
  # no inbox at all is the newest thread promoted anyway: no inbox sees the group through it.
  def target_for(sources, system_row)
    current = group_contact.conversations.where(inbox_id: system_row.inbox_id).order(:id).last
    return current if current

    promoted = sources.reverse.find { |source| on?(source.inbox_id) }
    promoted ||= sources.last if on_inbox_ids.empty?
    promoted ? promote(promoted, system_row) : open_group_conversation(system_row)
  end

  def open_group_conversation(system_row)
    Whatsapp::Session::Inbound::ConversationFinder.new(inbox: system_row.inbox, contact: group_contact, contact_inbox: system_row).perform
  end

  # Copies first, so the handling reads the history as kept. Emptied, the old conversations go.
  def consolidate(target, others, origins)
    Whatsapp::Groups::HistoryMerge::Duplicates.new(target).perform
    Whatsapp::Groups::HandlingMerge.new(target: target, others: others).perform
    Whatsapp::Groups::HistoryMerge::Dependents.new(target: target, origins: origins).perform
    others.each { |source| source.reload.destroy! }
  end

  # The newest thread of an inbox the group is on in becomes the group's conversation, as it is:
  # status, assignee, labels and link. But for a bot: the system inbox runs none, and a bot left
  # assigned would still be sent every message of the group (AgentBotListener#agent_bots_for), so it
  # goes, and a conversation waiting on it is open for a person.
  def promote(conversation, system_row)
    changes = { inbox_id: system_row.inbox_id, contact_inbox_id: system_row.id, assignee_agent_bot_id: nil, ai_assignee_type: nil }
    changes[:status] = Conversation.statuses[:open] if conversation.pending?
    conversation.update_columns(changes) # rubocop:disable Rails/SkipsModelValidations
    conversation
  end

  # rubocop:disable Rails/SkipsModelValidations
  def move(source, target, origin, keep_notes:)
    messages = Message.where(conversation_id: source.id)
    messages = messages.where(private: false) if keep_notes
    mark_account_authors(messages, origin)
    messages.where(message_type: :outgoing, private: false, sent_via_inbox_id: nil).update_all(sent_via_inbox_id: origin.id)
    name_delivering_inbox(messages, origin)
    messages.update_all(conversation_id: target.id, inbox_id: target.inbox_id)
  end

  # As a live delivery into the group's conversation names it (Whatsapp::Session::Inbound::MessageAttributes).
  # Nothing in a real inbox names one yet: only a delivery into the system inbox does.
  def name_delivering_inbox(messages, origin)
    merge_content_attributes(messages.incoming) { |attributes| attributes.merge(Whatsapp::Groups::Admission::DELIVERED_BY => origin.id) }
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

      # As a live delivery stores it (Whatsapp::Session::Inbound::MessageAttributes): an echo, which
      # counts as the account's answer.
      echoed = incoming.where(sender_id: sender.id)
      merge_content_attributes(echoed) { |attributes| attributes.merge('external_echo' => true) }
      echoed.update_all(message_type: Message.message_types[:outgoing], sender_type: nil, sender_id: nil, sent_via_inbox_id: author.id)
    end
  end

  # Written in bulk, but as Rails writes them: Postgres prints JSON in another form, and a row whose
  # raw value Rails would not write back the same reads as changed once it is read, which every
  # `with_lock` on it (a file download, an edit, a revoke) then refuses.
  def merge_content_attributes(messages)
    type = Message.type_for_attribute('content_attributes')
    messages.reorder(nil).select(:id, :content_attributes).find_in_batches(batch_size: 500) do |batch|
      rows = batch.filter_map do |message|
        attributes = message.content_attributes.to_h
        merged = yield(attributes)
        [message.id, type.serialize(merged)] if merged != attributes
      end
      next if rows.empty?

      values = rows.map { |id, raw| "(#{Integer(id)}, #{Message.connection.quote(raw)})" }.join(', ')
      Message.connection.exec_update("UPDATE messages SET content_attributes = v.raw::json FROM (VALUES #{values}) AS v(id, raw) " \
                                     'WHERE messages.id = v.id')
    end
  end
  # rubocop:enable Rails/SkipsModelValidations
end

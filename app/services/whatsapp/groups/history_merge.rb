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
# A group can also hold more than one conversation in the system inbox, on an installation that went
# back to .177.1 after .178 (#1097), which shows the system inbox as an ordinary one. Those are merged
# too, as they are: they already are the group's, and what they hold already names its inboxes.
#
# Returns the real inboxes whose conversations were moved, nil when there was nothing to merge.
class Whatsapp::Groups::HistoryMerge
  attr_reader :group_contact

  def initialize(group_contact)
    @group_contact = group_contact
  end

  def perform
    return retype_lone_system_thread if sources.none?

    system_row = Whatsapp::Groups::SystemInbox.row_for!(group_contact)
    # Under the group's lock, which every live delivery takes too, leased for as long as a history
    # import leases a chat: a big group's merge must not outlive the lock and race a delivery. One
    # transaction per group: a merge that fails half way leaves the old conversations as they were,
    # with their messages, assignee, labels and status, for the next run to merge whole.
    Whatsapp::Groups::SystemInbox.under_group_lock(group_contact, ttl: Whatsapp::Session::Inbound::Locks::IMPORT_CHAT_LOCK_TTL) do
      Conversation.transaction do
        # The row lock every path that opens the group's conversation takes (ConversationBuilder,
        # Admission#group_conversation), so none of them opens a second one while this picks it.
        system_row.lock!
        merge(sources, system_row)
      end
    end
  end

  private

  # The group's conversations in real inboxes, but for one that only holds the notes of an inbox
  # the group is off in, which a run before this one left there. And every conversation of it in the
  # system inbox but the one its messages are filed in.
  def sources
    @sources ||= (real_threads + extra_system_threads).sort_by { |thread| [thread.last_activity_at ? 0 : 1, thread.last_activity_at.to_f, thread.id] }
  end

  def real_threads
    threads = group_contact.conversations.group_type_group
                           .where(inbox_id: Inbox.where(channel_type: 'Channel::Whatsapp', whatsapp_groups_system: false).select(:id))
                           .includes(:inbox).to_a
    only_notes = Message.where(conversation_id: threads.map(&:id)).reorder(nil).group(:conversation_id).having('BOOL_AND(private)')
                        .pluck(:conversation_id)
    threads.reject do |thread|
      (only_notes.include?(thread.id) && !on?(thread.inbox_id)) ||
        thread.additional_attributes.to_h[Whatsapp::Groups::ReplicaMigration::Rollback::ARCHIVE]
    end
  end

  def extra_system_threads
    system_inbox = Whatsapp::Groups::SystemInbox.find(group_contact.account)
    return [] if system_inbox.nil?

    threads = group_contact.conversations.where(inbox_id: system_inbox.id).includes(:inbox).order(:id).to_a
    threads[0...-1] || []
  end

  def system?(inbox) = Whatsapp::Groups::SystemInbox.system?(inbox)

  # On as the group's v3 audience counts it (Whatsapp::Groups::UpgradeRestore::Audience): turned on,
  # the number still in the group, and a provider that takes part in groups.
  def on?(inbox_id)
    @on_inbox_ids ||= Whatsapp::Groups::UpgradeRestore::Audience.visible_rows.where(contact_id: group_contact.id).pluck(:inbox_id)
    @on_inbox_ids.include?(inbox_id)
  end

  def merge(sources, system_row)
    return [] if sources.empty?

    # Read before a promotion moves one of them out of its inbox.
    origins = sources.to_h { |source| [source.id, source.inbox] }
    target = target_for(sources, system_row)
    sources.each { |source| move(source, target, origins.fetch(source.id), keep_notes: notes_stay?(source, target, origins)) }
    kept_with_notes = (sources - [target]).select { |source| Message.exists?(conversation_id: source.id) }
    consolidate(target, sources - [target] - kept_with_notes, origins.except(*kept_with_notes.map(&:id)))
    real_inbox_ids(origins)
  end

  def real_inbox_ids(origins) = origins.values.reject { |inbox| system?(inbox) }.map(&:id).uniq

  # A note of the system inbox was written for whoever sees the group: it goes wherever the group is.
  def notes_stay?(source, target, origins)
    origin = origins.fetch(source.id)
    source != target && !system?(origin) && !on?(origin.id)
  end

  # The one ConversationFinder files the group's next message in, else the newest thread of an inbox
  # the group is on in, promoted. With none, a new one is opened, so the notes of an inbox the group
  # is off in stay there, for whatever inbox turns the group on later.
  def target_for(sources, system_row)
    # Every copy of a message is in one of these while the merge runs.
    pick_target(sources, system_row).tap { |target| @thread_ids = (sources.map(&:id) << target.id).uniq }
  end

  def pick_target(sources, system_row)
    current = as_group(group_contact.conversations.where(inbox_id: system_row.inbox_id).order(:id).last, system_row)
    return current if current

    promoted = sources.reverse.find { |source| on?(source.inbox_id) }
    promoted ? promote(promoted, system_row) : open_group_conversation(system_row)
  end

  # Written past the model callbacks, as the history it restores rather than a customer opening one:
  # no webhook or automation fires for it. The database numbers it (`display_id`).
  def open_group_conversation(system_row)
    now = Time.current
    id = Conversation.insert!({ account_id: group_contact.account_id, inbox_id: system_row.inbox_id, contact_id: group_contact.id, # rubocop:disable Rails/SkipsModelValidations
                                contact_inbox_id: system_row.id, group_type: Conversation.group_types[:group],
                                status: Conversation.statuses[:open], created_at: now, updated_at: now, last_activity_at: now },
                              returning: :id).rows.first.first
    Conversation.find(id)
  end

  # Nothing to merge, but the group's one conversation in the system inbox may have been opened there
  # by hand on .177.1 (#1097), typed as an individual one, which no agent of a real inbox can open.
  # Retyped, it is seen through other inboxes than before: [] has the audience refreshed, nil is a no-op.
  def retype_lone_system_thread
    return unless Whatsapp::Groups::SystemInbox.find(group_contact.account)

    system_row = Whatsapp::Groups::SystemInbox.row_for!(group_contact)
    thread = group_contact.conversations.where(inbox_id: system_row.inbox_id).order(:id).last
    return if thread.nil? || (thread.group_type_group? && thread.contact_inbox_id == system_row.id)

    as_group(thread, system_row)
    []
  end

  # Typed as the group's, as ConversationFinder repairs it when it files the next message, and filed
  # under the group's own row of the system inbox: one opened by hand there while .177.1 showed it as
  # an ordinary inbox is neither, and may hang off a second row with a generated source id, which no
  # reply can be sent to and no delivery looks under (#1097).
  def as_group(conversation, system_row)
    return conversation if conversation.nil?

    changes = {}
    changes[:group_type] = Conversation.group_types[:group] unless conversation.group_type_group?
    changes[:contact_inbox_id] = system_row.id unless conversation.contact_inbox_id == system_row.id
    conversation.update_columns(changes) if changes.any? # rubocop:disable Rails/SkipsModelValidations
    conversation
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
    unless system?(origin)
      # Before an echo of another number of the account becomes outgoing: its file was delivered here too.
      name_delivering_inbox(messages, origin)
      mark_account_authors(messages, origin)
      messages.where(message_type: %i[outgoing template], private: false, sent_via_inbox_id: nil).update_all(sent_via_inbox_id: origin.id)
    end
    messages.update_all(conversation_id: target.id, inbox_id: target.inbox_id)
  end

  # As a live delivery into the group's conversation names it (Whatsapp::Session::Inbound::MessageAttributes).
  # A message the owner model relayed into the owner's conversation already names the inbox that
  # delivered it, which stays.
  def name_delivering_inbox(messages, origin)
    key = Whatsapp::Groups::Admission::DELIVERED_BY
    merge_content_attributes(messages.incoming) { |attributes| attributes.key?(key) ? attributes : attributes.merge(key => origin.id) }
  end

  # What another number of the account wrote reached this inbox as a participant's message: it is
  # stored as the group's conversation stores it, as sent through that number. Who wrote it is the
  # author the message recorded when it arrived (`external_author`), not the contact as it is now:
  # a contact edited or merged into a number of the account since did not write as the account. A
  # message stored before authors were recorded is asked about its contact.
  def mark_account_authors(messages, origin)
    incoming = messages.incoming.where(sender_type: 'Contact')
    # Only who wrote it is asked, which reads the group and the account's numbers, not this row.
    admission = Whatsapp::Groups::Admission.new(inbox: origin, group_contact_inbox: ContactInbox.new(contact: group_contact, inbox: origin))
    authors = {}
    incoming.reorder(nil).select(:id, :sender_id, :source_id, :content_attributes).find_in_batches(batch_size: 1000) do |batch|
      senders = Contact.where(id: batch.map(&:sender_id).uniq).index_by(&:id)
      borrowed = recorded_by_copies(batch)
      batch.group_by { |message| author_key(message, borrowed) }.each do |key, written|
        author = authors.fetch(key) { authors[key] = author_of(admission, key, senders) }
        echo(incoming.where(id: written.map(&:id)), author) if author
      end
    end
  end

  # The author the message recorded (phone and LID, as WhatsApp named them), else the one another
  # copy of it recorded (a provider that did not record authors stored this one), else its contact.
  def author_key(message, borrowed)
    recorded(message) || borrowed[message.source_id] || message.sender_id
  end

  def recorded(message) = message.content_attributes.to_h['external_author'].to_h.slice('phone', 'lid').compact_blank.presence

  # { source_id => the author another copy recorded }, for the messages of the batch that recorded none.
  def recorded_by_copies(batch)
    missing = batch.reject { |message| recorded(message) }.filter_map(&:source_id).compact_blank.uniq
    return {} if missing.empty?

    Message.where(conversation_id: @thread_ids, source_id: missing).select(:id, :source_id, :content_attributes).each_with_object({}) do |copy, found|
      found[copy.source_id] ||= recorded(copy)
    end.compact
  end

  def author_of(admission, key, senders)
    return admission.recorded_author(phone: key['phone'], lid: key['lid']) if key.is_a?(Hash)

    admission.account_author(senders[key], from_me: false)
  end

  # As a live delivery stores it (Whatsapp::Session::Inbound::MessageAttributes): an echo, which
  # counts as the account's answer.
  def echo(echoed, author)
    merge_content_attributes(echoed) { |attributes| attributes.merge('external_echo' => true) }
    echoed.update_all(message_type: Message.message_types[:outgoing], sender_type: nil, sender_id: nil, sent_via_inbox_id: author.id)
  end

  # Written in bulk, but as Rails writes them: Postgres prints JSON in another form, and a row whose
  # raw value Rails would not write back the same reads as changed once it is read, which every
  # `with_lock` on it (a file download, an edit, a revoke) then refuses.
  def merge_content_attributes(messages)
    type = Message.type_for_attribute('content_attributes')
    # Locked as read, so a delete or an edit an agent makes meanwhile is not written over.
    messages.reorder(nil).lock.select(:id, :content_attributes).find_in_batches(batch_size: 500) do |batch|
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

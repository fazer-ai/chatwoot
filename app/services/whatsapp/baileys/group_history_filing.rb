# The group half of Whatsapp::Baileys::HistoryImporter: a group's history is filed in its one
# conversation in the account's system inbox (#1050), through the Admission of the importing inbox.
module Whatsapp::Baileys::GroupHistoryFiling
  private

  # A group is the one chat whose author changes from message to message, so its sender is
  # resolved per message while the group contact and its thread are resolved once.
  #
  # Filed in the group's one conversation in the account's system inbox (Whatsapp::Groups::Admission),
  # whichever member's phone the history comes from, each message once. Only from the group's
  # boundary on: what it sent while no number kept it is not kept, so an archive files nothing and
  # a gap files what the inbox missed while offline.
  #
  # The gap can show a new group as a live message would (Whatsapp::Groups::Admission#record_message!).
  # Kept from the coverage boundary on, not from this run's first message: the frames of one gap are
  # separate jobs and may run newest first, and the boundary admits every one of them and no archive.
  # The archive only records that the inbox is in the group.
  def record_group_run(admission, run, archived)
    last = sent_at_of(run.last) || Time.current
    archived ? admission.record_activity!(at: last) : admission.record_message!(sent_at: watermark, at: last)
  end

  # The group the window cut from the dump (MessagingHistorySet#group_seen): listed on the inbox
  # and named, as its archive would have left it, with nothing filed.
  def register_group
    @raw_message = group_seen
    row, = find_or_create_group_contact
    Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: row).record_activity!(at: sent_at_of(group_seen))
  end

  def import_group_run(run, archived)
    @group_contact_inbox, @group_contact = find_or_create_group_contact
    admission = Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: @group_contact_inbox)
    record_group_run(admission, run, archived)
    # Nothing when the group is not kept (Admission#with_lock).
    admission.with_lock(ttl: inbound::Locks::IMPORT_CHAT_LOCK_TTL) { file_group_run(admission, admitted(admission, run), archived) } || []
  ensure
    @filing_admission = @relayed_incoming = @sent_via_number = @replica_stamp = nil
  end

  def file_group_run(admission, run, archived)
    return [] if run.empty?

    @filing_admission = admission
    # One thread, the system inbox being locked to one conversation, opened under the system row's
    # lock (Admission#group_conversation), the lock the dashboard takes to open the group's first
    # thread: otherwise each could open one.
    conversation = track(admission.group_conversation(archived: archived, occurred_at: sent_at_of(run.first)))
    run.filter_map do |raw|
      @raw_message = raw
      sender = group_history_author(admission)
      add_group_member(@group_contact, sender) if sender
      write(reaction_thread(raw, admission.filing_inbox) || conversation, sender, raw)
    end
  end

  # Read as the account sees it, as on the live path (GroupRelayHandler#relayed_participant): the
  # participant who wrote it, nil when one of the account's numbers did (`@sent_via_number`).
  def group_history_author(admission)
    from_me = @raw_message.dig(:key, :fromMe) == true
    resolve_group_sender_contact unless from_me
    @sent_via_number = admission.account_author(from_me ? nil : @sender_contact, from_me: from_me)
    return replica_history_author(admission, from_me) if admission.replica?

    @relayed_incoming = @sent_via_number.nil?
    @sender_contact if @relayed_incoming
  end

  # In a replica, as this phone saw it (GroupRelayHandler#replica_participant).
  def replica_history_author(admission, from_me)
    @replica_stamp = admission.replica_author_stamp(@sent_via_number)
    @sent_via_number = nil
    @relayed_incoming = !from_me
    @sender_contact unless from_me
  end

  # What the group sent before its boundary is not kept, whenever an import brings it, and what
  # another member already filed is not filed twice.
  def admitted(admission, run)
    run = run.select { |raw| admission.admits_history_at?(sent_at_of(raw)) }
    ids = run.filter_map { |raw| raw.dig(:key, :id) }
    stored = admission.replica_messages.where(source_id: ids).pluck(:source_id).to_set
    # With the replicas off, what this inbox's replica filed before stays there and is not filed again.
    stored.merge(admission.group_messages.where(source_id: ids).pluck(:source_id)) unless admission.replica? || admission.system_row.nil?
    run.reject { |raw| stored.include?(raw.dig(:key, :id)) }
  end
end

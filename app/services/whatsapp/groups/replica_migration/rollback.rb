# Undoes Whatsapp::Groups::ReplicaMigration (MigrateWhatsappGroupsToReplicas#down): each moved group
# files in its system conversation again, which the move kept untouched, and nothing its replicas
# received after the move is lost.
#
# For each group moved, under its replicas' locks and in a transaction of its own:
#
# - What the replicas hold that the system conversation does not (a message with a WhatsApp id it does
#   not have, or anything without an id written after the move but a private note) is copied into its latest
#   system conversation, once: the same WhatsApp message in several replicas is copied from one row,
#   the account's own copy first. An echo of one of the account's numbers is copied as that number's
#   send (`sent_via_inbox_id`), its file moves with it, and a reply or reaction points at the system row
#   it answers. Activity lines are not copied: each replica wrote its own.
# - What changed after the move on a message the system conversation holds goes back to its system row:
#   an edit, a deletion (which takes the row's file too) and a file a replica downloaded for it.
# - A private note written in a replica after the move stays there, with that inbox's agents: the system
#   conversation is seen through every inbox the group is on in (#1142). The replica keeps only those
#   notes and stops being a replica, as an older group conversation of the inbox.
# - Every other replica of the group goes, with its rows, and the shared records nobody points at any
#   more. What hangs off it (reporting events, mentions, pins, participants, notifications) moves to the
#   system conversation first (Whatsapp::Groups::HistoryMerge::Dependents), which refuses to delete a
#   replica something it does not know still points at.
# - The system conversation files from the latest boundary of the inboxes the group is on in, as the
#   replicas did: a group turned off everywhere and back on after the move does not take back the history
#   of the time it was off.
# - The system rows stop pointing at the shared records and read their own text again.
# - The record of the move goes, and with it the group files in the system inbox.
#
# Then the automation rules the move rewrote get their conditions back.
class Whatsapp::Groups::ReplicaMigration::Rollback # rubocop:disable Metrics/ClassLength
  MIGRATED_FROM = Whatsapp::Groups::ReplicaMigration::Copier::MIGRATED_FROM
  # A conversation a rollback left with an inbox's private notes only: a restore of the legacy history
  # (Whatsapp::Groups::HistoryMerge) leaves it where it is, whether or not the group is on in that inbox.
  ARCHIVE = 'group_rollback_notes'.freeze
  Audience = Whatsapp::Groups::UpgradeRestore::Audience

  # `group_ids` and `account_ids` limit it to some groups and to the rules of some accounts (the load test
  # of the move, on a database that may hold real accounts), the whole installation when nil.
  def initialize(group_ids: nil, account_ids: nil)
    @group_ids = group_ids
    @account_ids = account_ids
  end

  def perform
    records = WhatsappGroupReplicaMigration.includes(:group_contact)
    records = records.where(group_contact_id: @group_ids) if @group_ids
    records.find_each do |record|
      group_contact = record.group_contact
      next record.destroy! if group_contact.nil?

      Whatsapp::Groups::SystemInbox.under_group_lock(group_contact, ttl: Whatsapp::Session::Inbound::Locks::IMPORT_CHAT_LOCK_TTL) do
        Conversation.transaction { roll_back(record, group_contact) }
      end
      Whatsapp::Groups::Replicas.forget(group_contact)
    end
    Whatsapp::Groups::ReplicaMigration::Rules.new(account_ids: @account_ids).restore
  end

  private

  def roll_back(record, group_contact) # rubocop:disable Metrics/AbcSize
    replicas = @replicas = moved_replicas(record, group_contact)
    threads = Conversation.where(id: record.system_conversation_ids).order(:id).to_a
    @thread = @live_pairs = nil
    @copied = {}
    @target = -> { @thread ||= threads.last || open_thread(group_contact) }
    kept = @kept = Message.where(conversation_id: threads.map(&:id)).index_by(&:id)
    sync_kept(record, kept, replicas)
    reclaim_files(kept, replicas)
    copy_back(record, threads, replicas)
    Message.where(conversation_id: threads.map(&:id)).where.not(group_message_content_id: nil)
           .update_all(group_message_content_id: nil) # rubocop:disable Rails/SkipsModelValidations
    move_schedules(replicas)
    repoint_messages(record, replicas)
    archives = keep_notes(record, replicas)
    remove_replicas(replicas - archives)
    restore_boundary(group_contact)
    # Correlated, by the partial index on messages.group_message_content_id: per group, not a scan of
    # every shared message in the installation.
    GroupMessageContent.where(group_contact_id: group_contact.id)
                       .where.not(Message.where('messages.group_message_content_id = group_message_contents.id').arel.exists).delete_all
    record.destroy!
  end

  # The replicas the move opened, and any opened since, told apart by id rather than by `created_at`: a
  # replica a history import opens carries the date of the WhatsApp message that opened it (#1142). A
  # replica from before the move (an account that had turned replicas on and off again, which no release
  # let an installation do) is older than the first the move opened, and stays as it was.
  def moved_replicas(record, group_contact)
    replicas = Conversation.group_replicas.where(contact_id: group_contact.id)
    replicas = replicas.where(conversations: { id: record.replica_conversation_ids.min.. }) if record.replica_conversation_ids.present?
    replicas.pluck(:id)
  end

  def copy_back(record, threads, replicas)
    rows = rows_to_copy(record, threads, replicas)
    return if rows.empty?

    thread = @target.call
    rows.each { |row| @copied[row.id] = copy_row(row, thread) }
    point_replies(@copied, thread)
  end

  # What the replicas hold that the system conversation does not: each WhatsApp message once (its
  # own inbox's row over an echo), and the other rows with no WhatsApp id written after the move.
  def rows_to_copy(record, threads, replicas)
    # A private note written after the move stays in its replica (#keep_notes), with an external id too.
    candidates = Message.where(conversation_id: replicas, private: false).where.not(message_type: :activity)
                        .where.not("COALESCE((messages.content_attributes #>> '{}')::jsonb ? :key, false)", key: MIGRATED_FROM)
                        .includes(:group_message_content).order(:created_at, :id)
    with_id, without_id = candidates.partition { |row| row.source_id.present? }
    (fresh(with_id, known_source_ids(threads)) + without_id.select { |row| row.created_at > record.migrated_at })
      .sort_by { |row| [row.created_at, row.id] }
  end

  def known_source_ids(threads)
    Message.where(conversation_id: threads.map(&:id)).where.not(source_id: [nil, '']).reorder(nil).distinct.pluck(:source_id).to_set
  end

  def fresh(rows, known)
    one_delivery(rows.reject { |row| known.include?(row.source_id) })
  end

  # The rows of each WhatsApp message from one replica only, every row of it (a share of several contacts
  # is one row per card): the replica whose copy is its own number's, not an echo, else the first.
  def one_delivery(rows)
    rows.group_by(&:source_id).values.flat_map do |copies|
      copies.group_by(&:conversation_id).values.min_by { |delivery| [delivery.first.account_echo? ? 1 : 0, delivery.map(&:id).min] }
    end
  end

  # What changed after the move on a message the system conversation already holds (an edit, which the
  # shared record took, a deletion, a delivery status) is written back on the system row each copy came
  # from (Copier::MIGRATED_FROM), from the replica that changed it last: its text is the shared record's,
  # which holds every edit. A private note or a card is matched to its own row, not by WhatsApp id.
  def sync_kept(record, kept, replicas)
    copies = changed_since(record, replicas).group_by { |copy| copy.content_attributes.to_h[MIGRATED_FROM].to_i }
    live_duplicates(kept, replicas).each { |origin, rows| (copies[origin] ||= []).concat(rows) }
    copies.each do |origin, changed|
      row = kept[origin]
      write_state(row, changed.max_by { |copy| [copy.updated_at, copy.id] }) if row
    end
    carry_revokes(kept, replicas)
  end

  # A revoke the contact made, which a newer worker stored on its own row, goes to the system row of the
  # same WhatsApp id even when that row keeps its own text (HistoryMerge::Duplicates#complete).
  def carry_revokes(kept, replicas)
    live_pairs(kept, replicas).each do |row, live|
      next unless live.content_attributes.to_h['deleted_by_contact'] && !row.reload.content_attributes.to_h['deleted_by_contact']

      row.update_columns(content_attributes: row.content_attributes.to_h.merge('deleted_by_contact' => true)) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  # A message a newer worker filed in a replica and an older one in the system conversation too, which
  # catch-up did not copy again (Copier#present_filter): the replica's own row is the one edited,
  # deleted or given its file since. Its state goes to the system row of the same WhatsApp id when it
  # holds more (HistoryMerge::Duplicates#completeness, in short): a placeholder never replaces readable text.
  def live_duplicates(kept, replicas)
    live_pairs(kept, replicas).each_with_object({}) do |(row, live), found|
      (found[row.id] ||= []) << live if fuller?(live, row)
    end
  end

  # [system row, replica row] of each message both workers filed, each card of a share with the card in
  # the same place of the other delivery (HistoryMerge::Duplicates#places_of).
  def live_pairs(kept, replicas)
    @live_pairs ||= begin
      by_source = shared_rows(kept)
      live_rows(replicas, by_source.keys).group_by { |row| [row.source_id, row.conversation_id] }.flat_map do |(source_id, _), rows|
        in_place(by_source[source_id].sort_by(&:id), rows.sort_by(&:id))
      end
    end
  end

  def shared_rows(kept) = kept.values.select { |row| row.source_id.present? && !row.private }.group_by(&:source_id)

  def live_rows(replicas, source_ids)
    return [] if source_ids.empty?

    Message.where(conversation_id: replicas, source_id: source_ids, private: false).where.not(message_type: :activity)
           .where.not("COALESCE((messages.content_attributes #>> '{}')::jsonb ? :key, false)", key: MIGRATED_FROM)
           .includes(:group_message_content).to_a
  end

  # Each replica row with the system row in its place, or the only one.
  def in_place(system_rows, rows)
    rows.each_with_index.filter_map do |row, place|
      target = system_rows[place] || (system_rows.first if system_rows.one?)
      [target, row] if target
    end
  end

  def fuller?(live, row) = (rank(live) <=> rank(row)) == 1

  def rank(message)
    attributes = message.content_attributes.to_h
    failed = attributes['is_unsupported'] || attributes['media_unavailable']
    # A later edit wins over an earlier one, by the provider's `edited_at` (HistoryMerge::Duplicates#later_edit).
    [attributes['deleted'] ? 1 : 0, attributes['is_edited'] ? 1 : 0, attributes['edited_at'].to_i, failed ? 0 : 1]
  end

  def changed_since(record, replicas)
    Message.where(conversation_id: replicas).where('messages.updated_at > ?', record.migrated_at)
           .where("(messages.content_attributes #>> '{}')::jsonb ? :key", key: MIGRATED_FROM)
           .includes(:group_message_content).to_a
  end

  def write_state(row, copy)
    attributes = copy.content_attributes.to_h.except(Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR, MIGRATED_FROM, 'in_reply_to')
    attributes['in_reply_to'] = row.content_attributes['in_reply_to'] if row.content_attributes.to_h.key?('in_reply_to')
    # A reply retried through the replica and sent there is that send (#1142): its WhatsApp id with it.
    row.update_columns(content: copy.content, processed_message_content: copy.processed_message_content, # rubocop:disable Rails/SkipsModelValidations
                       content_attributes: attributes, status: copy.status_before_type_cast, source_id: copy.source_id.presence || row.source_id)
    # Deleted through the replica, which let go of the shared record and so of the file the system row
    # holds for it (#1142).
    Attachment.where(message_id: row.id).find_each(&:destroy!) if attributes['deleted']
  end

  # A file a replica's copy got after the move (a download the history was still waiting for), which the
  # system row it came from does not hold, goes to that row before the replicas' rows go (#1142).
  def reclaim_files(kept, replicas)
    holders = Message.where(conversation_id: replicas, id: Attachment.select(:message_id))
                     .where("(messages.content_attributes #>> '{}')::jsonb ? :key", key: MIGRATED_FROM)
    holders.find_each do |copy|
      row = kept[copy.content_attributes.to_h[MIGRATED_FROM].to_i]
      # Its own files, not the ones it reads through the shared record (MessageGroupContent::Readers).
      next if row.nil? || row.content_attributes.to_h['deleted'] || Attachment.exists?(message_id: row.id)

      Attachment.where(message_id: copy.id).update_all(message_id: row.id) # rubocop:disable Rails/SkipsModelValidations
    end
    reclaim_live_files(kept, replicas)
  end

  # A message a newer worker filed with its file in a replica and an older one filed without it in the
  # system conversation: catch-up did not copy it again (Copier#present_filter), so its file is on the
  # replica's own row, which goes. The system row of the same WhatsApp id takes it.
  def reclaim_live_files(kept, replicas)
    live_pairs(kept, replicas).each do |row, holder|
      next if row.content_attributes.to_h['deleted'] || Attachment.exists?(message_id: row.id) || !Attachment.exists?(message_id: holder.id)

      Attachment.where(message_id: holder.id).update_all(message_id: row.id) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  # What points at a replica's row about to go (a survey answer, a notification, a call) points at the
  # system row of the same message, as HistoryMerge::Duplicates#repoint does (#1142). Only the rows
  # something points at are looked up: a group's history is tens of thousands of rows.
  def repoint_messages(record, replicas)
    gone = Message.where(conversation_id: replicas).where.not(id: kept_notes(record, replicas).select(:id))
    mapping = referenced(gone).filter_map { |message| (to = system_row_for(message)) && [message.id, to] }.to_h
    return if mapping.empty?

    repoint = Whatsapp::Groups::HistoryMerge::Repoint
    repoint.tables_with('message_id', except: %w[attachments]).each { |table| repoint.remap(table, 'message_id', mapping, on_conflict: :drop) }
    %w[primary secondary].each do |actor|
      repoint.remap('notifications', "#{actor}_actor_id", mapping, scope: "t.#{actor}_actor_type = 'Message'")
    end
  end

  def referenced(rows)
    repoint = Whatsapp::Groups::HistoryMerge::Repoint
    ids = repoint.tables_with('message_id', except: %w[attachments]).flat_map do |table|
      ActiveRecord::Base.connection.select_values("SELECT DISTINCT message_id FROM #{table} WHERE message_id IN (#{rows.select(:id).to_sql})")
    end
    ids += %w[primary secondary].flat_map do |actor|
      Notification.where("#{actor}_actor_type": 'Message', "#{actor}_actor_id": rows.select(:id)).distinct.pluck(:"#{actor}_actor_id")
    end
    Message.where(id: ids.uniq).to_a
  end

  def kept_notes(record, replicas)
    Message.where(conversation_id: replicas, private: true).where('messages.created_at > ?', record.migrated_at)
           .where.not("COALESCE((messages.content_attributes #>> '{}')::jsonb ? :key, false)", key: MIGRATED_FROM)
  end

  # The replicas holding a private note written in them after the move, kept with those notes only and
  # no longer marked as replicas.
  def keep_notes(record, replicas)
    notes = kept_notes(record, replicas)
    archives = notes.reorder(nil).distinct.pluck(:conversation_id)
    return [] if archives.empty?

    rest = Message.where(conversation_id: archives).where.not(id: notes.select(:id))
    Attachment.where(message_id: rest.select(:id)).find_each(&:destroy!)
    rest.in_batches(of: 5_000).delete_all
    unmarked = Arel::Nodes::InfixOperation.new('-', Conversation.arel_table[:additional_attributes],
                                               Arel::Nodes.build_quoted(ConversationGroupReplica::MARKER))
    archived = Arel::Nodes::InfixOperation.new('||', unmarked, Arel::Nodes.build_quoted({ ARCHIVE => true }.to_json))
    Conversation.where(id: archives).update_all(additional_attributes: archived) # rubocop:disable Rails/SkipsModelValidations
    # Their automation waits belonged to the replica's workflow, which is retired (as Dependents drops them).
    Whatsapp::Groups::ReplicaMigration.disarm(archives)
    move_message_dependents(archives)
    archives
  end

  # What hangs off a message that left a kept replica (a survey answer) follows the message's
  # conversation, and a notification about it too: the replica keeps only what its notes have.
  def move_message_dependents(archives)
    connection = ActiveRecord::Base.connection
    Whatsapp::Groups::HistoryMerge::Repoint.tables_with('conversation_id').each do |table|
      next unless connection.column_exists?(table, :message_id)

      connection.exec_update(<<~SQL.squish)
        UPDATE #{table} AS t SET conversation_id = m.conversation_id FROM messages m
        WHERE t.message_id = m.id AND t.conversation_id IN (#{archives.map { |id| Integer(id) }.join(', ')}) AND m.conversation_id <> t.conversation_id
      SQL
    end
    connection.exec_update(<<~SQL.squish)
      UPDATE notifications AS n SET primary_actor_id = m.conversation_id FROM messages m
      WHERE n.primary_actor_type = 'Conversation' AND n.primary_actor_id IN (#{archives.map { |id| Integer(id) }.join(', ')})
        AND n.secondary_actor_type = 'Message' AND n.secondary_actor_id = m.id AND m.conversation_id <> n.primary_actor_id
    SQL
  end

  def restore_boundary(group_contact)
    rows = Audience.visible_rows.where(contact_id: group_contact.id)
    return if !rows.exists? || rows.exists?(group_filed_since: nil)

    since = rows.minimum(:group_filed_since)
    ContactInbox.where(inbox_id: Audience.system_inbox_ids, contact_id: group_contact.id)
                .where('contact_inboxes.group_filed_since IS NULL OR contact_inboxes.group_filed_since < ?', since)
                .update_all(group_filed_since: since) # rubocop:disable Rails/SkipsModelValidations
  end

  def move_schedules(replicas)
    return unless [ScheduledMessage, RecurringScheduledMessage].any? { |model| model.exists?(conversation_id: replicas) }

    Whatsapp::Groups::ReplicaMigration::Schedules.new.back(replicas, @target.call)
    point_sent_schedules(replicas)
  end

  # A reply scheduled in a replica and already sent names the replica's row it produced: it names the
  # system row of the same message instead, before the replicas' rows go.
  def point_sent_schedules(replicas)
    ScheduledMessage.where(message_id: Message.where(conversation_id: replicas).select(:id)).includes(:message).find_each do |schedule|
      schedule.update_columns(message_id: system_row_for(schedule.message)) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def system_row_for(message)
    origin = message.content_attributes.to_h[MIGRATED_FROM].to_i
    return origin if @kept.key?(origin)
    return @copied[message.id] if @copied.key?(message.id)

    Message.where(conversation_id: @target.call.id, source_id: message.source_id).order(:id).pick(:id) if message.source_id.present?
  end

  def copy_row(row, thread) # rubocop:disable Metrics/AbcSize
    author = row.content_attributes.to_h[Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR]
    attributes = row.content_attributes.to_h.except(Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR)
    echo = author.present? && row.incoming?
    id = Message.insert!({ # rubocop:disable Rails/SkipsModelValidations
                           account_id: row.account_id, inbox_id: thread.inbox_id, conversation_id: thread.id,
                           message_type: Message.message_types[echo ? :outgoing : row.message_type], private: row.private,
                           status: row.status_before_type_cast, source_id: row.source_id, content_type: row.content_type_before_type_cast,
                           content_attributes: attributes, sender_type: echo ? nil : row.sender_type, sender_id: echo ? nil : row.sender_id,
                           external_source_ids: row.external_source_ids, additional_attributes: row.additional_attributes,
                           content: row.content, processed_message_content: row.processed_message_content, sentiment: row.sentiment,
                           sent_via_inbox_id: sent_via(row, echo, author), created_at: row.created_at, updated_at: row.updated_at
                         }, returning: :id).rows.first.first
    move_file(row, id)
    id
  end

  def sent_via(row, echo, author)
    return author.to_i if echo

    row.outgoing? && !row.private ? row.inbox_id : nil
  end

  # The copy takes the message's file from whichever replica row holds it.
  def move_file(row, id)
    holder = row.group_message_content&.attachments_message_id || row.id
    Attachment.where(message_id: Message.where(id: holder, conversation_id: @replicas).select(:id)).update_all(message_id: id) # rubocop:disable Rails/SkipsModelValidations
  end

  def point_replies(copied, thread)
    copied.each_value do |id|
      message = Message.find(id)
      target = message.content_attributes.to_h['in_reply_to']
      next if target.blank?

      source_id = Message.where(id: target).pick(:source_id)
      answered = source_id.present? && Message.where(conversation_id: thread.id, source_id: source_id).order(:id).pick(:id)
      attributes = answered ? message.content_attributes.merge('in_reply_to' => answered) : message.content_attributes.except('in_reply_to')
      message.update_columns(content_attributes: attributes) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def open_thread(group_contact)
    row = Whatsapp::Groups::SystemInbox.row_for!(group_contact)
    now = Time.current
    id = Conversation.insert!({ account_id: group_contact.account_id, inbox_id: row.inbox_id, contact_id: group_contact.id, # rubocop:disable Rails/SkipsModelValidations
                                contact_inbox_id: row.id, group_type: Conversation.group_types[:group],
                                status: Conversation.statuses[:open], created_at: now, updated_at: now, last_activity_at: now },
                              returning: :id).rows.first.first
    Conversation.find(id)
  end

  # The replicas' rows go past their callbacks, which would hand files around and announce deletions.
  # A file still on one of them is a copy the system row has too.
  def remove_replicas(replica_ids)
    return if replica_ids.empty?

    rows = Message.where(conversation_id: replica_ids)
    Attachment.where(message_id: rows.select(:id)).find_each(&:destroy!)
    rows.in_batches(of: 5_000).delete_all
    move_dependents(replica_ids)
    Conversation.where(id: replica_ids).find_each(&:destroy!)
  end

  def move_dependents(replica_ids)
    return unless dependents?(replica_ids)

    origins = Conversation.where(id: replica_ids).includes(:inbox).to_h { |replica| [replica.id, replica.inbox] }
    Whatsapp::Groups::HistoryMerge::Dependents.new(target: @target.call, origins: origins).perform
  end

  def dependents?(replica_ids)
    repoint = Whatsapp::Groups::HistoryMerge::Repoint
    repoint.tables_with('conversation_id', except: %w[messages]).any? { |table| repoint.count(table, 'conversation_id', replica_ids).positive? } ||
      %w[primary secondary].any? do |actor|
        repoint.count('notifications', "#{actor}_actor_id", replica_ids, scope: "#{actor}_actor_type = 'Conversation'").positive?
      end
  end
end

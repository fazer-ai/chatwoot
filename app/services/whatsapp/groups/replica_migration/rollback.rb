# Undoes Whatsapp::Groups::ReplicaMigration (MigrateWhatsappGroupsToReplicas#down): each moved group
# files in its system conversation again, which the move kept untouched, and nothing its replicas
# received after the move is lost.
#
# For each group moved, under its replicas' locks and in a transaction of its own:
#
# - What the replicas hold that the system conversation does not (a message with a WhatsApp id it does
#   not have, a private note or anything without an id written after the move) is copied into its latest
#   system conversation, once: the same WhatsApp message in several replicas is copied from one row,
#   the account's own copy first. An echo of one of the account's numbers is copied as that number's
#   send (`sent_via_inbox_id`), its file moves with it, and a reply or reaction points at the system row
#   it answers. Activity lines are not copied: each replica wrote its own.
# - Every replica of the group goes, with its rows, and the shared records nobody points at any more.
# - The system rows stop pointing at the shared records and read their own text again.
# - The record of the move goes, and with it the group files in the system inbox.
#
# Then the automation rules the move rewrote get their conditions back.
class Whatsapp::Groups::ReplicaMigration::Rollback
  def perform
    WhatsappGroupReplicaMigration.includes(:group_contact).find_each do |record|
      group_contact = record.group_contact
      next record.destroy! if group_contact.nil?

      Whatsapp::Groups::SystemInbox.under_group_lock(group_contact, ttl: Whatsapp::Session::Inbound::Locks::IMPORT_CHAT_LOCK_TTL) do
        Conversation.transaction { roll_back(record, group_contact) }
      end
      Whatsapp::Groups::Replicas.forget(group_contact)
    end
    Whatsapp::Groups::ReplicaMigration::Rules.new.restore
  end

  private

  def roll_back(record, group_contact)
    replicas = @replicas = Conversation.group_replicas.where(contact_id: group_contact.id).pluck(:id)
    threads = Conversation.where(id: record.system_conversation_ids).order(:id).to_a
    copy_back(record, group_contact, threads, replicas)
    Message.where(conversation_id: threads.map(&:id)).where.not(group_message_content_id: nil)
           .update_all(group_message_content_id: nil) # rubocop:disable Rails/SkipsModelValidations
    remove_replicas(replicas)
    GroupMessageContent.where(group_contact_id: group_contact.id)
                       .where.not(id: Message.where.not(group_message_content_id: nil).select(:group_message_content_id)).delete_all
    record.destroy!
  end

  def copy_back(record, group_contact, threads, replicas)
    rows = rows_to_copy(record, threads, replicas)
    return if rows.empty?

    thread = threads.last || open_thread(group_contact)
    copied = {}
    rows.each { |row| copied[row.id] = copy_row(row, thread) }
    point_replies(copied, thread)
  end

  # What the replicas hold that the system conversation does not: each WhatsApp message once (its
  # own inbox's row over an echo), and the notes and other rows with no WhatsApp id written after the move.
  def rows_to_copy(record, threads, replicas)
    candidates = Message.where(conversation_id: replicas).where.not(message_type: :activity).includes(:group_message_content).order(:created_at, :id)
    with_id, without_id = candidates.partition { |row| row.source_id.present? }
    (fresh(with_id, known_source_ids(threads)) + without_id.select { |row| row.created_at > record.migrated_at })
      .sort_by { |row| [row.created_at, row.id] }
  end

  def known_source_ids(threads)
    Message.where(conversation_id: threads.map(&:id)).where.not(source_id: [nil, '']).reorder(nil).distinct.pluck(:source_id).to_set
  end

  def fresh(rows, known)
    rows.reject { |row| known.include?(row.source_id) }
        .group_by(&:source_id).values.map { |copies| copies.min_by { |row| [row.account_echo? ? 1 : 0, row.id] } }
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
    Conversation.where(id: replica_ids).find_each(&:destroy!)
  end
end

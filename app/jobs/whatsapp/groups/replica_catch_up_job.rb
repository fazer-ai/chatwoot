# Copies into the replicas of the groups moved by Whatsapp::Groups::ReplicaMigration whatever their
# system conversation received after the move: during the deploy, a worker of the previous release
# still files there. Enqueued by the migration and run hourly (Internal::TriggerHourlyScheduledItemsJob);
# a group with nothing new costs one query. A WhatsApp message a replica already holds is not copied
# again.
class Whatsapp::Groups::ReplicaCatchUpJob < ApplicationJob
  queue_as :low

  def perform
    return unless WhatsappGroupReplicaMigration.ready?

    WhatsappGroupReplicaMigration.includes(:group_contact).find_each { |record| catch_up(record) }
  end

  private

  def catch_up(record)
    group_contact = record.group_contact
    return if group_contact.nil?

    threads = system_threads(record, group_contact)
    return unless behind?(record, threads)

    return move_again(record, group_contact) if record.replica_conversation_ids.empty?

    replicas = destinations(record, group_contact)

    copy_late(record, threads, replicas)
  end

  # The replicas the move recorded, and those opened since (the group turned on in another inbox, a
  # conversation of an inbox opened after one was resolved), told apart by id as Rollback does (#1142).
  def destinations(record, group_contact)
    Conversation.includes(:contact_inbox).where(id: record.replica_conversation_ids).to_a |
      Conversation.includes(:contact_inbox).group_replicas.where(contact_id: group_contact.id)
                  .where(conversations: { id: record.replica_conversation_ids.min.. }).to_a
  end

  # The conversations the move recorded, and any an older worker opened in the system inbox after it
  # (the group had no conversation there yet when it moved).
  def system_threads(record, group_contact)
    Conversation.where(id: record.system_conversation_ids)
                .or(Conversation.where(contact_id: group_contact.id, inbox_id: Whatsapp::Groups::UpgradeRestore::Audience.system_inbox_ids))
                .order(:id).to_a
  end

  # Something an older worker filed in the system inbox after the last copy, a conversation it opened, or
  # a reply it scheduled there (which writes no message).
  def behind?(record, threads)
    ids = threads.map(&:id)
    (ids - record.system_conversation_ids).any? ||
      Message.where(conversation_id: ids).exists?(['id > ?', record.copied_through_message_id.to_i]) ||
      Whatsapp::Groups::ReplicaMigration::Schedules::OPEN.any? do |model, statuses|
        model.where(conversation_id: ids, status: statuses).exists?(['created_at > ?', record.migrated_at])
      end
  end

  # A group that moved with no conversation, so with no replica, and got one since: it moves again, whole,
  # into the replica a newer worker opened in an inbox meanwhile and a new one in each other inbox (#1142).
  # Its record is replaced in the move's own transaction, so a move that fails leaves it to the next run.
  def move_again(_record, group_contact)
    Whatsapp::Groups::ReplicaMigration.new(group_ids: [group_contact.id], again: true).perform
  end

  # Under the group's lock, only into the replicas of the inboxes the group is still seen through, each
  # from its own filing boundary (#1142): turning the group off in an inbox, or back on, takes the same
  # lock, and a live delivery there would not have been filed either. An inbox the group was turned on in
  # since, with no replica yet, gets one when something was filed for it.
  def copy_late(record, threads, replicas)
    Whatsapp::Groups::SystemInbox.under_group_lock(record.group_contact) do
      Conversation.transaction do
        copier = Whatsapp::Groups::ReplicaMigration::Copier.new(record.group_contact, threads, { rows: [], off: false })
        open = destinations_now(record, threads, replicas, copier)
        copier.adopt(open, from_boundary: true)
        copier.catch_up(after: record.copied_through_message_id)
        Whatsapp::Groups::ReplicaMigration::Schedules.new.forward(threads, open)
        Whatsapp::Groups::ReplicaMigration.disarm(threads.map(&:id))
        record.update!(system_conversation_ids: threads.map(&:id),
                       replica_conversation_ids: record.replica_conversation_ids | (replicas + open).map(&:id),
                       copied_through_message_id: copier.copied_through || record.copied_through_message_id)
      end
    end
  end

  # The replicas of the inboxes the group is seen through now, read under the lock, plus one opened for
  # each of them with none yet.
  def destinations_now(record, threads, replicas, copier)
    rows = Whatsapp::Groups::UpgradeRestore::Audience.visible_rows.where(contact_id: record.group_contact.id).to_a
    open = replicas.select { |replica| rows.map(&:id).include?(replica.contact_inbox_id) }
    open + missing(record, threads, rows, open).map { |row| copier.open_late(threads.last, row) }
  end

  # The rows the group is seen through with no replica, for which an older worker filed something sent
  # from their filing boundary on, or scheduled a reply through their number.
  def missing(record, threads, rows, open)
    rows.reject { |row| open.any? { |replica| replica.contact_inbox_id == row.id } }.select do |row|
      late_for?(record, threads, row) || scheduled_through?(threads, row)
    end
  end

  def late_for?(record, threads, row)
    sent_at = Whatsapp::Groups::ReplicaMigration::Copier::SENT_AT.gsub('m.', 'messages.')
    late = Message.where(conversation_id: threads.map(&:id)).where.not(message_type: :activity)
                  .where('messages.id > ?', record.copied_through_message_id.to_i)
    late = late.where("#{sent_at} >= ?", row.group_filed_since.floor) if row.group_filed_since
    late.exists?
  end

  def scheduled_through?(threads, row)
    Whatsapp::Groups::ReplicaMigration::Schedules::OPEN.any? do |model, statuses|
      model.where(conversation_id: threads.map(&:id), status: statuses)
           .exists?(['COALESCE(sent_via_inbox_id, inbox_id) = ?', row.inbox_id])
    end
  end
end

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

    replicas = Conversation.where(id: record.replica_conversation_ids).includes(:contact_inbox).to_a
    return move_again(record, group_contact) if replicas.empty?

    copy_late(record, threads, replicas)
  end

  # The conversations the move recorded, and any an older worker opened in the system inbox after it
  # (the group had no conversation there yet when it moved).
  def system_threads(record, group_contact)
    Conversation.where(id: record.system_conversation_ids)
                .or(Conversation.where(contact_id: group_contact.id, inbox_id: GroupAudience.system_inbox_ids))
                .order(:id).to_a
  end

  # Something an older worker filed in the system inbox after the last copy, or a conversation it opened.
  def behind?(record, threads)
    (threads.map(&:id) - record.system_conversation_ids).any? ||
      Message.where(conversation_id: threads.map(&:id)).exists?(['id > ?', record.copied_through_message_id.to_i])
  end

  # A group that moved with no conversation, so with no replica, and got one since: it moves again, whole.
  def move_again(record, group_contact)
    record.destroy!
    Whatsapp::Groups::Replicas.forget(group_contact)
    Whatsapp::Groups::ReplicaMigration.new(group_ids: [group_contact.id]).perform
  end

  def copy_late(record, threads, replicas)
    Whatsapp::Groups::SystemInbox.under_group_lock(record.group_contact) do
      Conversation.transaction do
        copier = Whatsapp::Groups::ReplicaMigration::Copier.new(record.group_contact, threads, rows: [], off: false)
        copier.adopt(replicas)
        copier.catch_up(after: record.copied_through_message_id)
        Whatsapp::Groups::ReplicaMigration::Schedules.new.forward(threads, replicas)
        record.update!(system_conversation_ids: threads.map(&:id),
                       copied_through_message_id: copier.copied_through || record.copied_through_message_id)
      end
    end
  end
end

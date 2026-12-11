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
    threads = Conversation.where(id: record.system_conversation_ids).order(:id).to_a
    return if record.group_contact.nil? || !behind?(record, threads)

    replicas = Conversation.where(id: record.replica_conversation_ids).includes(:contact_inbox).to_a
    return if replicas.empty?

    copy_late(record, threads, replicas)
  end

  # Something an older worker filed in the system conversation after the last copy.
  def behind?(record, threads)
    Message.where(conversation_id: threads.map(&:id)).exists?(['id > ?', record.copied_through_message_id.to_i])
  end

  def copy_late(record, threads, replicas)
    Whatsapp::Groups::SystemInbox.under_group_lock(record.group_contact) do
      Conversation.transaction do
        copier = Whatsapp::Groups::ReplicaMigration::Copier.new(record.group_contact, threads, rows: [], off: false)
        copier.adopt(replicas)
        copier.catch_up(after: record.copied_through_message_id)
        record.update!(copied_through_message_id: copier.copied_through) if copier.copied_through
      end
    end
  end
end

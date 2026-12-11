class Internal::TriggerHourlyScheduledItemsJob < ApplicationJob
  queue_as :scheduled_jobs

  def perform
    Channels::Whatsapp::HealthSyncSchedulerJob.perform_later
    # The upgrade's restore of the WhatsApp groups, held back while groups were off.
    # Also a group still to move to replicas: turned on by a worker of the previous release during the
    # deploy, or every group while they were off (Whatsapp::Groups::ReplicaMigration#perform).
    Whatsapp::Groups::UpgradeRestoreJob.perform_later if Whatsapp::Session::Registry.groups_enabled? && restore_or_move_pending?
    # What a system conversation of a group moved to replicas received after the move.
    Whatsapp::Groups::ReplicaCatchUpJob.perform_later
  end

  private

  def restore_or_move_pending?
    Whatsapp::Groups::UpgradeRestore.deferred? || (WhatsappGroupReplicaMigration.ready? && Whatsapp::Groups::ReplicaMigration.pending?)
  end
end

Internal::TriggerHourlyScheduledItemsJob.prepend_mod_with('Internal::TriggerHourlyScheduledItemsJob')

class Internal::TriggerHourlyScheduledItemsJob < ApplicationJob
  queue_as :scheduled_jobs

  def perform
    Channels::Whatsapp::HealthSyncSchedulerJob.perform_later
    Internal::RecoverDataExportsJob.perform_later
    enqueue_group_upgrade if Whatsapp::Session::Registry.groups_enabled?
    # What a system conversation of a group moved to replicas received after the move.
    Whatsapp::Groups::ReplicaCatchUpJob.perform_later
  end

  private

  # The upgrade's restore of the WhatsApp groups, held back while groups were off, which moves what it
  # restores to replicas right after. Else only the move of a group still filed in the system inbox: turned
  # on by a worker of the previous release during the deploy, or every group while they were off
  # (Whatsapp::Groups::ReplicaMigration#perform).
  def enqueue_group_upgrade
    if Whatsapp::Groups::UpgradeRestore.deferred?
      Whatsapp::Groups::UpgradeRestoreJob.perform_later
    elsif WhatsappGroupReplicaMigration.ready? && Whatsapp::Groups::ReplicaMigration.pending?
      Whatsapp::Groups::ReplicaMigrationJob.perform_later
    end
  end
end

Internal::TriggerHourlyScheduledItemsJob.prepend_mod_with('Internal::TriggerHourlyScheduledItemsJob')

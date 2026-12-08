class Internal::TriggerHourlyScheduledItemsJob < ApplicationJob
  queue_as :scheduled_jobs

  def perform
    Channels::Whatsapp::HealthSyncSchedulerJob.perform_later
    # The upgrade's restore of the WhatsApp groups, held back while groups were off.
    Whatsapp::Groups::UpgradeRestoreJob.perform_later if Whatsapp::Groups::UpgradeRestore.deferred? && GroupAudience.groups_enabled?
  end
end

Internal::TriggerHourlyScheduledItemsJob.prepend_mod_with('Internal::TriggerHourlyScheduledItemsJob')

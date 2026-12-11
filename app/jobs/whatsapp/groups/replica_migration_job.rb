# The move to replicas (Whatsapp::Groups::ReplicaMigration) of the groups still filed in a system inbox,
# on its own: for an installation where the upgrade's legacy restore is done and only the move is left
# (Internal::TriggerHourlyScheduledItemsJob). The restore (Whatsapp::Groups::UpgradeRestoreJob) rewrites
# the rules naming a system inbox its own way, and running it again here would do so before the move
# keeps and translates them (#1142).
class Whatsapp::Groups::ReplicaMigrationJob < ApplicationJob
  queue_as :low

  def perform
    Whatsapp::Groups::ReplicaMigration.new.perform if Whatsapp::Session::Registry.groups_enabled?
  end
end

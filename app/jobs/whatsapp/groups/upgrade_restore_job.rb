class Whatsapp::Groups::UpgradeRestoreJob < ApplicationJob
  queue_as :low

  # A restore that runs after the move to replicas (#1134), held back while groups were off, puts the
  # groups it restores in the system inbox: they move to replicas right after. Not while the restore
  # migration itself runs, before the move's own migration has created its record.
  def perform
    Whatsapp::Groups::UpgradeRestore.new.perform
    Whatsapp::Groups::ReplicaMigration.new.perform if WhatsappGroupReplicaMigration.ready? && !Whatsapp::Groups::UpgradeRestore.deferred?
  end
end

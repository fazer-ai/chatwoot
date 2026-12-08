class Whatsapp::Groups::UpgradeRestoreJob < ApplicationJob
  queue_as :low

  def perform
    Whatsapp::Groups::UpgradeRestore.new.perform
  end
end

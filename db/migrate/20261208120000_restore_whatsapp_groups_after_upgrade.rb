class RestoreWhatsappGroupsAfterUpgrade < ActiveRecord::Migration[8.0]
  def up
    Whatsapp::Groups::UpgradeRestoreJob.perform_now
  end

  def down; end
end

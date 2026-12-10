# Turning WhatsApp group replicas off for an account (Whatsapp::Groups::Replicas) sends the groups
# filed in replicas back to the account's system inbox for what arrives from then on.
module AccountWhatsappGroupReplicas
  extend ActiveSupport::Concern

  included do
    after_update_commit :return_groups_to_system_inbox, if: :whatsapp_group_replicas_turned_off?
  end

  private

  def whatsapp_group_replicas_turned_off?
    before, after = saved_change_to_settings
    return false if before.nil? && after.nil?

    before.to_h[Whatsapp::Groups::Replicas::SETTING] == true && after.to_h[Whatsapp::Groups::Replicas::SETTING] != true
  end

  def return_groups_to_system_inbox
    Whatsapp::Groups::ReplicasOffJob.perform_later(id)
  end
end

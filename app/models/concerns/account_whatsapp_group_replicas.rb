# Turning WhatsApp group replicas off for an account (Whatsapp::Groups::Replicas) sends the groups
# filed in replicas back to the account's system inbox for what arrives from then on.
module AccountWhatsappGroupReplicas
  extend ActiveSupport::Concern

  included do
    after_update_commit :return_groups_to_system_inbox, if: :whatsapp_group_replicas_turned_off?
  end

  # Cast, so the Super Admin form's "true"/"false" and the settings API's booleans store the same.
  def whatsapp_group_replicas=(value)
    super(ActiveModel::Type::Boolean.new.cast(value))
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

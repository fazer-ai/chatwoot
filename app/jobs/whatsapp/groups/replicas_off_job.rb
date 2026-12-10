# The account turned WhatsApp group replicas off (AccountWhatsappGroupReplicas): every group that
# files in replicas and is on in some inbox gets its row in the system inbox, which is what makes it
# file there again (Whatsapp::Groups::Replicas.group?), from now on. The replicas keep their history.
class Whatsapp::Groups::ReplicasOffJob < ApplicationJob
  queue_as :low

  def perform(account_id)
    account = Account.find_by(id: account_id)
    return if account.nil? || account.settings.to_h[Whatsapp::Groups::Replicas::SETTING] == true

    group_contacts(account).find_each { |group_contact| return_to_system_inbox(group_contact) }
  end

  private

  def group_contacts(account)
    Contact.where(account_id: account.id, group_type: :group)
           .where(id: ContactInbox.where(group_enabled: true).select(:contact_id))
  end

  def return_to_system_inbox(group_contact)
    return if Whatsapp::Groups::SystemInbox.row_for(group_contact)

    Whatsapp::Groups::SystemInbox.move_boundary!(Whatsapp::Groups::SystemInbox.row_for!(group_contact), Time.current)
  end
end

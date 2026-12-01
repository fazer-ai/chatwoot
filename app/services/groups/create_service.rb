class Groups::CreateService
  pattr_initialize [:inbox!, :subject!, :participants!]

  def perform
    group_data = channel.create_group(subject, format_participants)
    group_jid = group_data&.dig(:id)
    raise Whatsapp::Session::Errors::ProviderUnavailable, 'Group JID missing from response' if group_jid.blank?

    show_here(group_jid)
    { group_jid: group_jid }
  end

  private

  # A group the agent created is shown in the inbox it was created from, unlike one the
  # number was added to, which stays hidden until an admin picks its inbox. Its conversation
  # is opened here, since the agent asked for it and the dashboard waits for it to open the
  # thread, while a group an admin shows waits for its next message.
  def show_here(group_jid)
    row = ::ContactInboxWithContactBuilder.new(
      source_id: group_jid.split('@').first, inbox: inbox,
      contact_attributes: { name: subject, identifier: group_jid, group_type: :group }
    ).perform
    Whatsapp::Groups::OwnerChange.new(contact_inbox: row).perform
    admission = Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: row.reload)
    admission.owner_conversation if admission.filed?
  rescue Whatsapp::Groups::OwnerChange::NotAMember
    nil
  end

  def channel
    inbox.channel
  end

  def format_participants
    participants.map { |phone| "#{phone.delete('+')}@s.whatsapp.net" }
  end
end

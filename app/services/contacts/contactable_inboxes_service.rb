class Contacts::ContactableInboxesService
  pattr_initialize [:contact!]

  def get
    account = contact.account
    account.inboxes.filter_map { |inbox| get_contactable_inbox(inbox) }
  end

  private

  def get_contactable_inbox(inbox)
    case inbox.channel_type
    when 'Channel::TwilioSms'
      twilio_contactable_inbox(inbox)
    when 'Channel::Whatsapp'
      whatsapp_contactable_inbox(inbox)
    when 'Channel::Sms'
      sms_contactable_inbox(inbox)
    when 'Channel::Email'
      email_contactable_inbox(inbox)
    when 'Channel::Api'
      api_contactable_inbox(inbox)
    when 'Channel::WebWidget'
      website_contactable_inbox(inbox)
    end
  end

  def website_contactable_inbox(inbox)
    latest_contact_inbox = inbox.contact_inboxes.where(contact: @contact).last
    return unless latest_contact_inbox
    # FIXME : change this when multiple conversations comes in
    return if latest_contact_inbox.conversations.present?

    { source_id: latest_contact_inbox.source_id, inbox: inbox }
  end

  def api_contactable_inbox(inbox)
    latest_contact_inbox = inbox.contact_inboxes.where(contact: @contact).last
    source_id = latest_contact_inbox&.source_id || SecureRandom.uuid

    { source_id: source_id, inbox: inbox }
  end

  def email_contactable_inbox(inbox)
    return if @contact.email.blank?

    { source_id: @contact.email, inbox: inbox }
  end

  def whatsapp_contactable_inbox(inbox)
    return whatsapp_group_inbox(inbox) if @contact.group_type_group?
    return if @contact.phone_number.blank?

    # Remove the plus since thats the format 360 dialog uses
    { source_id: @contact.phone_number.delete('+'), inbox: inbox }
  end

  # A group is reached only through a number the provider recorded in it, under the group's own
  # id (ContactInboxBuilder makes no membership from a request), never through its phone. And
  # only through the one its conversation lives in (Whatsapp::Groups::Admission.replies_through?):
  # another member's thread could not send.
  def whatsapp_group_inbox(inbox)
    membership = group_memberships[inbox.id]
    return if membership.nil? || !Whatsapp::Groups::Admission.handles_groups?(inbox)

    { source_id: membership.source_id, inbox: inbox }
  end

  def group_memberships
    @group_memberships ||= offered_group_rows.group_by(&:inbox_id).transform_values(&:first)
  end

  def offered_group_rows
    rows = group_rows_in_group
    return rows unless Whatsapp::Session::Registry.groups_enabled?

    owner = Whatsapp::Groups::Admission.filing_owner(@contact) || Whatsapp::Groups::OwnerBackfill.candidate(@contact)
    rows.select { |row| row.id == owner&.id }
  end

  # Only rows that name the group, the oldest first: an older row an API call wrote under a phone
  # or another group's id is never offered (Whatsapp::Groups::SendAs.group_id would refuse it).
  def group_rows_in_group
    @contact.contact_inboxes.where(group_left_at: nil).order(:id).to_a
            .select { |row| Whatsapp::Groups::SendAs.addresses_group?(@contact, row.source_id) }
  end

  def sms_contactable_inbox(inbox)
    return if @contact.phone_number.blank?

    { source_id: @contact.phone_number, inbox: inbox }
  end

  def twilio_contactable_inbox(inbox)
    return if @contact.phone_number.blank?

    case inbox.channel.medium
    when 'sms'
      { source_id: @contact.phone_number, inbox: inbox }
    when 'whatsapp'
      { source_id: "whatsapp:#{@contact.phone_number}", inbox: inbox }
    end
  end
end

Contacts::ContactableInboxesService.prepend_mod_with('Contacts::ContactableInboxesService')

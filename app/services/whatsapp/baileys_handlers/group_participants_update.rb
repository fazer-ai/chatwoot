module Whatsapp::BaileysHandlers::GroupParticipantsUpdate
  include Whatsapp::BaileysHandlers::Helpers
  include Whatsapp::BaileysHandlers::Concerns::GroupContactMessageHandler
  include Whatsapp::BaileysHandlers::Concerns::GroupEventHelper

  private

  def process_group_participants_update
    data = processed_params[:data]
    return if data.blank?

    group_jid, author, action, participants = data.values_at(:id, :author, :action, :participants)
    return unless valid_participant_update?(group_jid, action, participants)

    with_contact_lock(group_jid) do
      group_contact_inbox = find_or_create_group_contact_inbox_by_jid(group_jid)
      conversation = group_event_conversation(group_contact_inbox, departing: departing_rows(action, participants, group_contact_inbox))
      # A number of the account coming back counts whoever keeps the group, and whichever inbox
      # heard it: its own session may be down (Whatsapp::Groups::AccountNumbers).
      track_account_numbers_return(action, participants, group_contact_inbox)
      # A hidden group files no participant: only whether the account's numbers are still in it.
      return track_account_numbers_left(action, participants, group_contact_inbox) unless group_admission(group_contact_inbox).filed?

      group_contact = group_contact_inbox.contact

      contacts = participants.filter_map { |participant| find_or_create_participant_contact(participant) }
      return if contacts.empty?

      contacts.each { |contact| apply_participant_action(action, group_contact, contact) }
      create_participant_activity(conversation, action, contacts, author)
      dispatch_group_synced_event(group_contact)

      track_account_numbers_left(action, participants, group_contact_inbox, contacts)
    end
  end

  # The event carries no time, so another inbox's number comes back only when the group, read now
  # through this inbox's connection, still has it (Whatsapp::Groups::AccountNumbers.mark_returned).
  def track_account_numbers_return(action, participants, group_contact_inbox)
    return unless action == 'add'

    rows = account_number_rows(participants, group_contact_inbox)
    Whatsapp::Groups::AccountNumbers.mark_returned(rows, hearing_inbox: inbox) do
      @parties_in_group ||= Whatsapp::Groups::AccountNumbers.parties_in_group(inbox.channel, group_contact_inbox.contact.identifier)
    end
  end

  # A number of the account left or was removed. That only stops its inbox counting for the group
  # (ContactInbox#mark_group_left!): the group's conversation, kept in the system inbox, is left as
  # it is, since another number may still answer it. The filed path also matches the resolved
  # contacts, which may carry the phone a LID-only participant did not.
  def track_account_numbers_left(action, participants, group_contact_inbox, contacts = [])
    return unless action == 'remove'

    rows = account_number_rows(participants, group_contact_inbox) |
           Whatsapp::Groups::AccountNumbers.rows_for_contacts(group_contact_inbox.contact, contacts, hearing_inbox: inbox)
    Whatsapp::Groups::AccountNumbers.mark_left(rows)
  end

  # The rows of the account's numbers a removal takes out, which do not elect who writes its line
  # (Whatsapp::Groups::Admission#reports_events?).
  def departing_rows(action, participants, group_contact_inbox)
    action == 'remove' ? account_number_rows(participants, group_contact_inbox) : []
  end

  def account_number_rows(participants, group_contact_inbox)
    parties = participants.map { |participant| [extract_phone_from_participant(participant), extract_lid_from_participant(participant)] }
    Whatsapp::Groups::AccountNumbers.rows_for_parties(group_contact_inbox.contact, parties, hearing_inbox: inbox)
  end

  def valid_participant_update?(group_jid, action, participants)
    group_jid.present? && action.present? && participants.present? && action.in?(%w[add remove promote demote])
  end

  def apply_participant_action(action, group_contact, contact)
    case action
    when 'add'
      add_group_member(group_contact, contact, role: :member)
    when 'remove'
      remove_group_member(group_contact, contact)
    when 'promote'
      update_group_member_role(group_contact, contact, :admin)
    when 'demote'
      update_group_member_role(group_contact, contact, :member)
    end
  end

  def create_participant_activity(conversation, action, contacts, author_jid)
    return if conversation.nil?

    locale = inbox.account.locale || I18n.default_locale
    action = resolve_effective_action(action, author_jid, contacts)

    content = I18n.with_locale(locale) { build_activity_content(action, contacts, resolve_author_name(author_jid)) }

    conversation.messages.create!(
      account_id: conversation.account_id,
      inbox_id: conversation.inbox_id,
      message_type: :activity,
      content: content
    )
  end

  def resolve_effective_action(action, author_jid, contacts)
    return 'join' if action == 'add' && author_jid.blank?
    return 'leave' if action == 'remove' && author_is_participant?(author_jid, contacts)

    action
  end

  def author_is_participant?(author_jid, contacts)
    return false if author_jid.blank?

    author_lid = author_jid.split('@').first
    contacts.any? { |c| c.identifier&.start_with?(author_lid) || c.phone_number&.delete('+') == author_lid }
  end

  def build_activity_content(action, contacts, author_name)
    names = contacts.map { |c| c.name.presence || c.phone_number || c.identifier }

    return I18n.t("conversations.activity.group_participants.#{action}", contact_name: names.first) if action.in?(%w[join leave])

    params = { author_name: author_name }

    if names.one?
      params[:contact_name] = names.first
      I18n.t("conversations.activity.group_participants.#{action}.single", **params)
    else
      params[:contact_names] = names[..-2].join(', ')
      params[:last_contact_name] = names.last
      I18n.t("conversations.activity.group_participants.#{action}.multiple", **params)
    end
  end
end

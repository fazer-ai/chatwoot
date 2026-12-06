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
      conversation = group_event_conversation(group_contact_inbox)
      # This inbox's own number coming back counts whoever keeps the group: another inbox keeping
      # it files the roster below, and that path only ever sees the number leave.
      track_own_group_return(action, participants, group_contact_inbox)
      # A hidden group files no participant: only whether this inbox's own number is still in it.
      return track_own_group_departure(action, participants, group_contact_inbox) unless group_admission(group_contact_inbox).filed?

      group_contact = group_contact_inbox.contact

      contacts = participants.filter_map { |participant| find_or_create_participant_contact(participant) }
      return if contacts.empty?

      contacts.each { |contact| apply_participant_action(action, group_contact, contact) }
      create_participant_activity(conversation, action, contacts, author)
      dispatch_group_synced_event(group_contact)

      track_inbox_left(action, author, contacts, group_contact_inbox)
    end
  end

  def track_own_group_return(action, participants, group_contact_inbox)
    group_contact_inbox.mark_group_rejoined! if action == 'add' && own_participant?(participants)
  end

  def track_own_group_departure(action, participants, group_contact_inbox)
    group_contact_inbox.mark_group_left! if action == 'remove' && own_participant?(participants)
  end

  def own_participant?(participants)
    participants.any? do |participant|
      Whatsapp::Session::Owner.owns_party?(inbox.channel, phone: extract_phone_from_participant(participant),
                                                          lid: extract_lid_from_participant(participant))
    end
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

  # This inbox's number left or was removed. That only stops this inbox counting for the group
  # (ContactInbox#mark_group_left!): the group's conversation, kept in the system inbox, is left as
  # it is, since another number may still answer it.
  def track_inbox_left(action, author_jid, contacts, group_contact_inbox)
    return unless action == 'remove'
    return unless inbox_phone_in_participants?(contacts)

    effective_action = resolve_effective_action(action, author_jid, contacts)
    return unless effective_action.in?(%w[leave remove])

    group_contact_inbox.mark_group_left!
  end

  def inbox_phone_in_participants?(contacts)
    inbox_phone = inbox.channel.phone_number&.delete('+')
    return false if inbox_phone.blank?

    contacts.any? { |c| c.phone_number&.delete('+') == inbox_phone }
  end
end

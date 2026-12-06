# Something changed in a group: its name, its description, one of its settings, or who
# is in it. Each change becomes an activity message in the group thread and, where the
# dashboard reads it, an attribute on the group contact.
class Whatsapp::Session::Inbound::Handlers::GroupUpdated < Whatsapp::Session::Inbound::Handlers::Base
  SETTINGS = Whatsapp::Session::Groups::Syncer::SETTINGS

  def perform
    return :ignored unless capability?(:groups)
    return :ignored unless changes.respond_to?(:any?) && changes.any?

    inbound::Locks.with_chat_lock(inbox, payload.group.id) do
      apply
      :handled
    end
  end

  private

  def changes = payload.changes

  def apply
    @resolver = inbound::GroupResolver.new(inbox: inbox, group: payload.group)
    result = @resolver.perform
    @group_contact = result.group_contact
    @group_contact_inbox = result.group_contact_inbox
    @conversation = @resolver.event_conversation(departing: account_rows_named('leave'))
    @activity = inbound::GroupActivityWriter.new(conversation: @conversation, actor: payload.actor, delivered_by: inbox)

    apply_subject
    apply_description
    apply_settings
    track_account_numbers_return
    # Members are filed as contacts, which a hidden group must not do: only whether the account's
    # numbers are still in it is recorded.
    @resolver.admission.filed? ? apply_participants : track_account_numbers_left
    dispatch_group_synced
  end

  def apply_subject
    return if changes.subject.blank?

    @group_contact.update!(name: changes.subject)
    @activity.write('subject_changed', value: changes.subject)
  end

  # An empty (not absent) description is the group removing it.
  def apply_description
    return if changes.description.nil?

    merge_attributes('description' => changes.description.presence)
    @activity.write(changes.description.present? ? 'description_changed' : 'description_removed')
  end

  def apply_settings
    SETTINGS.each do |member, key|
      raw = changes.public_send(member)
      next if raw.nil?

      value = Whatsapp::Session::Groups::Syncer.setting_value(member, raw)
      merge_attributes(key => value)
      @activity.write("#{key}_#{value ? 'enabled' : 'disabled'}")
    end
  end

  def apply_participants
    %w[join leave promote demote].each do |action|
      parties = Array(changes.public_send(action))
      next if parties.blank?

      contacts = parties.filter_map { |party| resolve_participant(party) }
      next if contacts.empty?

      contacts.each { |contact| apply_membership(action, contact) }
      @activity.write_participants(activity_action(action, parties), contacts)
      track_account_numbers_left(contacts) if action == 'leave'
    end
  end

  # A number of the account coming back counts whoever keeps the group, and whichever inbox heard
  # it: its own session may be down. Another inbox's number comes back only on a join newer than its
  # departure (Whatsapp::Groups::AccountNumbers.mark_returned).
  def track_account_numbers_return
    Whatsapp::Groups::AccountNumbers.mark_returned(account_rows_named('join'), hearing_inbox: inbox, at: happened_at)
  end

  # A number of the account left or was removed. That only stops its inbox counting for the group
  # (ContactInbox#mark_group_left!): the group's conversation, kept in the system inbox, is left as
  # it is, since another number may still answer it. The filed path also matches the resolved
  # contacts, which may carry the phone a LID-only party did not.
  def track_account_numbers_left(contacts = [])
    rows = account_rows_named('leave') | Whatsapp::Groups::AccountNumbers.rows_for_contacts(@group_contact, contacts, hearing_inbox: inbox)
    Whatsapp::Groups::AccountNumbers.mark_left(rows, at: happened_at)
  end

  def account_rows_named(action)
    parties = Array(changes.public_send(action)).map { |party| [party.try(:phone), party.try(:lid)] }
    Whatsapp::Groups::AccountNumbers.rows_for_parties(@group_contact, parties, hearing_inbox: inbox)
  end

  # When the change happened, as the session reports it (milliseconds), or nil when it does not.
  def happened_at
    Time.zone.at(payload.timestamp / 1000.0) if payload.timestamp.present?
  end

  def resolve_participant(party)
    inbound::ContactResolver.new(inbox: inbox, party: party)&.perform&.contact
  end

  # A promote or a demote is the first thing seen about a participant often enough: the
  # roster sync may never have run for this group, or the person joined before the inbox
  # existed. `update_member_role` only updates a membership that is already there and
  # says nothing otherwise, so the roster would keep omitting somebody the event just
  # confirmed is in the group. Adding with the reported role writes the same row and
  # creates it when it is missing.
  def apply_membership(action, contact)
    case action
    when 'join' then @resolver.add_member(@group_contact, contact)
    when 'leave' then @resolver.remove_member(@group_contact, contact)
    when 'promote' then @resolver.add_member(@group_contact, contact, role: :admin)
    when 'demote' then @resolver.add_member(@group_contact, contact, role: :member)
    end
  end

  # WhatsApp reports "someone was added" and "someone joined by link" the same way; the
  # difference is whether an actor did it.
  def activity_action(action, parties)
    case action
    when 'join' then payload.actor.blank? ? 'join' : 'add'
    when 'leave' then leaving_by_self?(parties) ? 'leave' : 'remove'
    else action
    end
  end

  def leaving_by_self?(parties)
    return true if payload.actor.blank?

    parties.any? { |party| party.source_id == payload.actor.source_id }
  end

  def merge_attributes(attributes)
    merged = (@group_contact.additional_attributes || {}).merge(attributes)
    @group_contact.update!(additional_attributes: merged) if merged != @group_contact.additional_attributes
  end

  def dispatch_group_synced
    @group_contact.reload
    Rails.configuration.dispatcher.dispatch(
      Events::Types::CONTACT_GROUP_SYNCED, Time.zone.now, contact: @group_contact, channel: channel
    )
  end
end

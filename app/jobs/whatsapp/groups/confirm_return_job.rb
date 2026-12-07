# Confirms that a number of the account is back in a WhatsApp group by reading the group through
# that number's own connection, and only then gives its row back (Whatsapp::Groups::AccountNumbers).
#
# Asked for when another inbox hears the number added, or when its own add carries no time, or
# cannot be ordered against an untimed departure, and may be a late copy. The roster another inbox
# reads, and the contact fields an agent can edit, say nothing about this number: only its own
# connection listing its own identity does.
#
# - One read at a time per row and departure: every member inbox hears the same add, and the first
#   to ask holds the slot (`request`). An add heard while the slot is held is remembered, and when
#   the read does not give the row back, one more read is made for it. A departure counted later
#   opens a new slot.
# - The group is read by the id its membership was created under (Whatsapp::Groups::SendAs), never
#   by the contact's editable identifier, and only where the provider reads one group by its id:
#   Baileys, and a session provider that serves the single-group read. Never the call that lists
#   every group of the connection. Elsewhere a group message delivered through the number still
#   brings it back.
# - No lock is held across the network call. The row's departure count is taken before the read,
#   and the result is applied only if no departure was counted meanwhile
#   (ContactInbox#confirm_group_return!), so a read that listed the number before it left again
#   gives nothing back.
# - A read that fails (timeout, the provider unavailable) is not an answer. It is retried a few
#   times with backoff, and the row stays out until one succeeds. A number whose connection is down
#   is not read at all, and its connection state is left as the provider reported it.
# - A confirmed return makes the number an active participant again where the group's roster
#   already had it, since its add was not filed while no number kept the group.
class Whatsapp::Groups::ConfirmReturnJob < ApplicationJob
  queue_as :default

  ATTEMPTS = 5
  # Covers the retries, so a burst of adds heard while one read is still being retried asks nothing.
  SLOT_TTL = 15.minutes

  class ReadUnavailable < StandardError; end

  retry_on ReadUnavailable, wait: :polynomially_longer, attempts: ATTEMPTS do |job, error|
    Rails.logger.warn("[WHATSAPP GROUPS] could not confirm the return of contact inbox #{job.arguments.first}: #{error.message}")
    settle(job.arguments.first, job.arguments.second, confirmed: false)
  end

  # `since` is when the return was heard, which the group counts from once it is confirmed.
  def self.request(row, since: nil)
    return if row.nil?

    since ||= Time.current
    departures = row.group_departures
    return perform_later(row.id, departures, since) if Redis::Alfred.set(slot_key(row.id, departures), '1', nx: true, ex: SLOT_TTL.to_i)

    Redis::Alfred.set(again_key(row.id, departures), since.utc.iso8601(6), nx: true, ex: SLOT_TTL.to_i)
  end

  def self.slot_key(row_id, departures) = "WHATSAPP::GROUPS::CONFIRM_RETURN::#{row_id}::#{departures}"
  def self.again_key(row_id, departures) = "WHATSAPP::GROUPS::CONFIRM_RETURN_AGAIN::#{row_id}::#{departures}"

  # Frees the slot once a read is over. When it did not give the row back and another add was heard
  # meanwhile, that add gets a read of its own.
  def self.settle(row_id, departures, confirmed:)
    again = Redis::Alfred.get(again_key(row_id, departures))
    Redis::Alfred.delete(again_key(row_id, departures))
    Redis::Alfred.delete(slot_key(row_id, departures))
    return if confirmed || again.blank?

    row = ContactInbox.find_by(id: row_id)
    request(row, since: Time.zone.parse(again)) if row&.group_left? && row.group_departures == departures
  end

  def perform(contact_inbox_id, departures_seen, since = nil)
    confirmed = confirm(contact_inbox_id, departures_seen, since)
    self.class.settle(contact_inbox_id, departures_seen, confirmed: confirmed)
  end

  private

  def confirm(contact_inbox_id, departures_seen, since)
    row = pending_row(contact_inbox_id, departures_seen)
    jid = group_jid(row)
    return false unless jid && readable?(row.inbox.channel)

    read_at = Time.current
    party = own_party(row.inbox.channel, jid)
    return false unless party && row.confirm_group_return!(departures_seen: departures_seen, read_at: read_at, since: since)

    reactivate_member(row, party)
    true
  end

  # The entry of the group's roster, read through `channel`, that is `channel`'s own number.
  def own_party(channel, jid)
    Array(roster(channel, jid)).find { |phone, lid| Whatsapp::Groups::AccountNumbers.owns?(channel, phone, lid) }
  end

  def readable?(channel) = single_group_read?(channel) && !disconnected?(channel)

  # The row, while it is still out since the departure the request was made for.
  def pending_row(contact_inbox_id, departures_seen)
    return unless Whatsapp::Session::Registry.groups_enabled?

    row = ContactInbox.find_by(id: contact_inbox_id)
    row if row&.group_left? && row.group_departures == departures_seen
  end

  # The id the membership was created under, when it names this group.
  def group_jid(row)
    return if row.nil?

    id = row.source_id.to_s.split('@').first
    "#{id}@g.us" if Whatsapp::Groups::SendAs.addresses_group?(row.contact, id)
  end

  # A channel converted to another provider keeps its rows, and reads no group here.
  def single_group_read?(channel)
    channel.is_a?(Channel::Whatsapp) && (channel.provider == 'baileys' || channel.session_provider?)
  end

  # A number whose connection is known to be down cannot read the group: nothing to retry until it
  # is back, and then a group message delivered through it says whether it is in. Its connection
  # state is the provider's to report, so nothing here touches it.
  def disconnected?(channel)
    state = channel.provider_connection.to_h['connection']
    state.present? && state != 'open'
  end

  # The group's participants as [phone, lid] pairs, read through `channel`. A provider that cannot
  # read one group by its id answers nothing, and the number comes back by a message instead.
  def roster(channel, jid)
    channel.session_provider? ? session_roster(channel, jid) : baileys_roster(channel, jid)
  rescue Whatsapp::Session::Errors::NotConnected, Whatsapp::Session::Errors::NotPaired, Whatsapp::Session::Errors::NotSupported,
         Whatsapp::Session::Errors::SessionNotFound => e
    Rails.logger.info("[WHATSAPP GROUPS] #{jid} not read through channel #{channel.id}: #{e.message}")
    nil
  rescue Whatsapp::Session::Errors::ProviderUnavailable, Timeout::Error, EOFError, Errno::ECONNREFUSED, Errno::ECONNRESET, SocketError => e
    raise ReadUnavailable, e.message if !e.respond_to?(:retryable?) || e.retryable?

    Rails.logger.warn("[WHATSAPP GROUPS] cannot read #{jid} through channel #{channel.id}: #{e.message}")
    nil
  end

  def session_roster(channel, jid)
    info = channel.session_backend.read_group(
      Whatsapp::Session::Model::Commands::GroupInfo.new(group: Whatsapp::Session::Model::Address.parse(jid))
    )
    raise ReadUnavailable, 'no group info' if info.nil?

    Array(info.participants).map { |participant| [participant.party&.phone, participant.party&.lid] }
  end

  def baileys_roster(channel, jid)
    metadata = channel.provider_service.group_metadata_without_error_handling(jid)
    raise ReadUnavailable, 'no group metadata' if metadata.blank?

    Array(metadata[:participants]).map { |participant| baileys_party(participant) }
  end

  # A participant is named by a phone JID or a LID in `id`, with the other form, when the provider
  # knows it, in `phoneNumber` or `lid`.
  def baileys_party(participant)
    user, server = participant[:id].to_s.split('@')
    phone = participant[:phoneNumber].to_s.split('@').first.presence || (user if server == 's.whatsapp.net')
    lid = (user if server == 'lid') || participant[:lid].to_s.split('@').first.presence
    [phone, lid]
  end

  # The membership the departure marked inactive, back to active. Only a participant the group's
  # roster already had: nothing new is filed here, and nothing at all while the group is not kept.
  def reactivate_member(row, party)
    phone, lid = party
    group_contact = row.contact
    Whatsapp::Groups::SystemInbox.under_group_lock(group_contact) do
      next unless Whatsapp::Groups::Admission.kept?(group_contact.reload)

      GroupMember.where(group_contact: group_contact, contact_id: participant_ids(group_contact.account_id, phone, lid), is_active: false)
                 .find_each { |member| member.update!(is_active: true) }
    end
  end

  def participant_ids(account_id, phone, lid)
    contacts = Contact.where(account_id: account_id)
    ids = lid.present? ? contacts.where(identifier: "#{lid}@lid").ids : []
    digits = Whatsapp::Session::PhoneMatch.digits(phone)
    digits.present? ? ids + contacts.where(phone_number: "+#{digits}").ids : ids
  end
end

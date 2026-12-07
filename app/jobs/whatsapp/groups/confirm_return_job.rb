# Confirms that a number of the account is back in a WhatsApp group by reading the group through
# that number's own connection, and only then gives its row back (Whatsapp::Groups::AccountNumbers).
#
# Asked for when another inbox hears the number added, or when its own add carries no time and may
# be a late copy. The roster another inbox reads, and the contact fields an agent can edit, say
# nothing about this number: only its own connection listing its own identity does.
#
# - One read per row and departure: every member inbox hears the same add, and the first to ask
#   holds the slot (`request`). A departure counted later opens a new one.
# - No lock is held across the network call. The row's departure count is taken before the read,
#   and the result is applied only if no departure was counted meanwhile
#   (ContactInbox#confirm_group_return!), so a read that listed the number before it left again
#   gives nothing back.
# - A read that fails (timeout, the provider unavailable) is not an answer. It is retried a few
#   times with backoff, and the row stays out until one succeeds.
# - One group, read by its id: never the call that lists every group of the connection.
class Whatsapp::Groups::ConfirmReturnJob < ApplicationJob
  queue_as :default

  ATTEMPTS = 5
  # Covers the retries, so a burst of adds heard while one read is still being retried asks nothing.
  SLOT_TTL = 15.minutes

  class ReadUnavailable < StandardError; end

  retry_on ReadUnavailable, wait: :polynomially_longer, attempts: ATTEMPTS do |job, error|
    Rails.logger.warn("[WHATSAPP GROUPS] could not confirm the return of contact inbox #{job.arguments.first}: #{error.message}")
  end

  def self.request(row)
    return if row.nil?
    return unless Redis::Alfred.set(slot_key(row), '1', nx: true, ex: SLOT_TTL.to_i)

    perform_later(row.id, row.group_departures)
  end

  def self.slot_key(row) = "WHATSAPP::GROUPS::CONFIRM_RETURN::#{row.id}::#{row.group_departures}"

  def perform(contact_inbox_id, departures_seen)
    row = pending_row(contact_inbox_id, departures_seen)
    channel = row&.inbox&.channel
    return unless channel.is_a?(Channel::Whatsapp) && !disconnected?(channel)

    read_at = Time.current
    parties = roster(channel, row.contact.identifier)
    return unless Whatsapp::Groups::AccountNumbers.listed?(channel, parties)

    row.confirm_group_return!(departures_seen: departures_seen, read_at: read_at)
  end

  private

  # The row, while it is still out since the departure the request was made for.
  def pending_row(contact_inbox_id, departures_seen)
    return unless Whatsapp::Session::Registry.groups_enabled?

    row = ContactInbox.find_by(id: contact_inbox_id)
    row if row&.group_left? && row.group_departures == departures_seen
  end

  # A number whose connection is known to be down cannot read the group: nothing to retry until it
  # is back, and then a group message delivered through it says whether it is in. Its connection
  # state is the provider's to report, so nothing here touches it.
  def disconnected?(channel)
    state = channel.provider_connection.to_h['connection']
    state.present? && state != 'open'
  end

  # The group's participants as [phone, lid] pairs, read through `channel`.
  def roster(channel, jid)
    channel.try(:session_provider?) ? session_roster(channel, jid) : baileys_roster(channel, jid)
  rescue Whatsapp::Session::Errors::NotConnected, Whatsapp::Session::Errors::NotPaired => e
    Rails.logger.info("[WHATSAPP GROUPS] #{jid} not read through channel #{channel.id}, not connected: #{e.message}")
    nil
  rescue Whatsapp::Session::Errors::ProviderUnavailable, Timeout::Error, EOFError, Errno::ECONNREFUSED, Errno::ECONNRESET, SocketError => e
    raise ReadUnavailable, e.message if !e.respond_to?(:retryable?) || e.retryable?

    Rails.logger.warn("[WHATSAPP GROUPS] cannot read #{jid} through channel #{channel.id}: #{e.message}")
    nil
  end

  def session_roster(channel, jid)
    info = channel.session_backend.group_info(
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
end

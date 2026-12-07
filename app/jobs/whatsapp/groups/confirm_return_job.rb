# Confirms that a number of the account is back in a WhatsApp group by reading the group through
# that number's own connection, and only then gives its row back (Whatsapp::Groups::AccountNumbers).
#
# Asked for when another inbox hears the number added, or when its own add carries no time, or
# cannot be ordered against an untimed departure, and may be a late copy. The roster another inbox
# reads, and the contact fields an agent can edit, say nothing about this number: only its own
# connection listing its own identity does.
#
# - One read at a time per row and departure: every member inbox hears the same add, and each add
#   is counted on one Redis counter. Only the add that takes it from zero asks for a read
#   (`request`). When a read does not give the row back, the adds it already answered are taken off
#   the counter in the same atomic step that tells whether more arrived meanwhile, and those get one
#   more read. A departure counted later opens a new counter.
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
  # Outlives the retries, so a burst of adds heard while one read is still being retried asks nothing.
  PENDING_TTL = 15.minutes

  class ReadUnavailable < StandardError; end

  retry_on ReadUnavailable, wait: :polynomially_longer, attempts: ATTEMPTS do |job, error|
    Rails.logger.warn("[WHATSAPP GROUPS] could not confirm the return of contact inbox #{job.arguments.first}: #{error.message}")
    Redis::Alfred.delete(pending_key(job.arguments.first, job.arguments.second))
  end

  # `since` is the provider's time of a join ordered after the departure, which the group counts
  # from once the return is confirmed. Without it, the group counts from the read.
  def self.request(row, since: nil)
    return if row.nil?

    departures = row.group_departures
    key = pending_key(row.id, departures)
    count, = Redis::Alfred.with do |conn|
      conn.multi do |transaction|
        transaction.incr(key)
        transaction.expire(key, PENDING_TTL.to_i)
      end
    end
    enqueue(key, row.id, departures, since) if count == 1
  end

  # An add that took the counter from zero and could not be queued gives the counter back, so the
  # next add, or the same webhook delivered again, asks for the read.
  def self.enqueue(key, *)
    job = perform_later(*)
    Redis::Alfred.delete(key) unless job && job.successfully_enqueued? != false
    job
  rescue StandardError
    Redis::Alfred.delete(key)
    raise
  end

  def self.pending_key(row_id, departures) = "WHATSAPP::GROUPS::CONFIRM_RETURN::#{row_id}::#{departures}"

  def perform(contact_inbox_id, departures_seen, since = nil)
    key = self.class.pending_key(contact_inbox_id, departures_seen)
    answered = Redis::Alfred.get(key).to_i
    return Redis::Alfred.delete(key) if confirm(contact_inbox_id, departures_seen, since)

    read_again(contact_inbox_id, departures_seen, key, answered)
  end

  private

  # The adds this read answered come off the counter. Any left arrived while it read, and get one
  # more read, through the same job, while the counter keeps every other add from asking.
  def read_again(contact_inbox_id, departures_seen, key, answered)
    left = Redis::Alfred.with { |conn| conn.decrby(key, [answered, 1].max) }
    return Redis::Alfred.delete(key) unless left.positive? && pending_row(contact_inbox_id, departures_seen)

    self.class.enqueue(key, contact_inbox_id, departures_seen)
  end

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
    Array(roster(channel, jid)).find { |phone, lid, _admin| Whatsapp::Groups::AccountNumbers.owns?(channel, phone, lid) }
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

  # The group's participants as [phone, lid, admin] entries, read through `channel`. A provider that cannot
  # read one group by its id answers nothing, and the number comes back by a message instead.
  def roster(channel, jid)
    channel.session_provider? ? session_roster(channel, jid) : baileys_roster(channel, jid)
  rescue Whatsapp::Session::Errors::NotConnected, Whatsapp::Session::Errors::NotPaired, Whatsapp::Session::Errors::NotSupported,
         Whatsapp::Session::Errors::SessionNotFound => e
    Rails.logger.info("[WHATSAPP GROUPS] #{jid} not read through channel #{channel.id}: #{e.message}")
    nil
  rescue Whatsapp::Session::Errors::ProviderUnavailable, Whatsapp::Session::Errors::RateLimited, Timeout::Error, EOFError, Errno::ECONNREFUSED,
         Errno::ECONNRESET, SocketError => e
    raise ReadUnavailable, e.message if !e.respond_to?(:retryable?) || e.retryable?

    Rails.logger.warn("[WHATSAPP GROUPS] cannot read #{jid} through channel #{channel.id}: #{e.message}")
    nil
  end

  def session_roster(channel, jid)
    info = channel.session_backend.read_group(
      Whatsapp::Session::Model::Commands::GroupInfo.new(group: Whatsapp::Session::Model::Address.parse(jid))
    )
    raise ReadUnavailable, 'no group info' if info.nil?

    Array(info.participants).map { |participant| [participant.party&.phone, participant.party&.lid, participant.admin?] }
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
    [phone, lid, participant[:admin].in?(%w[admin superadmin])]
  end

  # The membership the departure marked inactive, back to active, with the role the roster gives it
  # now. Only a participant the group's roster already had: nothing new is filed here, and nothing at
  # all while the group is not kept.
  def reactivate_member(row, party)
    phone, lid, admin = party
    group_contact = row.contact
    Whatsapp::Groups::SystemInbox.under_group_lock(group_contact) do
      next unless Whatsapp::Groups::Admission.kept?(group_contact.reload)

      GroupMember.where(group_contact: group_contact, contact_id: participant_ids(group_contact.account_id, phone, lid), is_active: false)
                 .find_each { |member| member.update!(is_active: true, role: admin ? :admin : :member) }
    end
  end

  def participant_ids(account_id, phone, lid)
    contacts = Contact.where(account_id: account_id)
    ids = lid.present? ? contacts.where(identifier: "#{lid}@lid").ids : []
    digits = Whatsapp::Session::PhoneMatch.digits(phone)
    digits.present? ? ids + contacts.where(phone_number: "+#{digits}").ids : ids
  end
end

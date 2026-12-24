# Up to when the inbox was receiving before it was paired again.
#
# The history a phone volunteers comes with a pairing: WhatsApp types it bootstrap, recent and
# full, and sends none of it on a plain reconnect. What the inbox missed is whatever is newer
# than the last message it received before the pairing. Inbound::Coverage read when a slice
# lands cannot say that: live messages resume before the dump does, and the first one moves
# the coverage past the whole outage.
#
# So the coverage is read when a pairing starts and kept. A session offering a QR or a pairing
# code is receiving nothing, and the value kept does not move afterwards, not even when a
# reply that failed during the outage is sent again and gets its id then.
#
# The oldest coverage kept decides, for every pairing of the last month. A pairing can end
# before its dump was delivered, and nothing says for certain when the last slice was filed:
# they are independent jobs in no order. Looking back too far costs next to nothing, since
# what the inbox received between two pairings is already there and is not filed twice.
#
# In Redis, like HistoryAnchors. Losing it costs a cut and never a message: a caller that does
# not know the pairing does not cut the `recent` part.
module Whatsapp::Session::PairingFrontier
  TTL = 30.days
  ISSUED_KEYS = %w[qr_data_url pairing_code].freeze

  module_function

  # Called with every connection state about to be written, under the channel's lock. Only the
  # first QR or code of an attempt starts a pairing: the ones that replace it say nothing new.
  # One that lands on an open session is late, and what the inbox received since would count
  # as received before.
  def observe(channel, incoming)
    previous = channel.provider_connection.to_h
    return if channel.inbox.nil? || previous['connection'] == 'open'

    incoming = incoming.to_h.stringify_keys
    if incoming['connection'] == 'open'
      pairing_opened(channel.inbox)
    elsif offering?(incoming) && !offering?(previous)
      pairing_started(channel.inbox)
    end
  end

  def known?(inbox)
    pairings(inbox).any?
  end

  # Nil when no pairing is known, and for the first one of an inbox that had received nothing.
  def read(inbox)
    coverage = pairings(inbox).filter_map { |pairing| pairing['coverage'] }.first
    coverage && Time.zone.parse(coverage)
  end

  def offering?(connection)
    connection.values_at(*ISSUED_KEYS).any?(&:present?)
  end

  # Codes nobody scans come here too, so an attempt replaces the one with the same coverage.
  def pairing_started(inbox)
    known = pairings(inbox)
    coverage = Whatsapp::Session::Inbound::Coverage.watermark(inbox)&.iso8601(6) || first_opened(known)
    kept = known.reject { |pairing| pairing['coverage'] == coverage }
    keep(inbox, kept << { 'started_at' => Time.current.iso8601(6), 'coverage' => coverage })
  end

  def pairing_opened(inbox)
    known = pairings(inbox)
    return if known.empty? || known.last['opened']

    known.last['opened'] = true
    keep(inbox, known)
  end

  # An inbox can be paired, drop and be paired again without a single live message. What it
  # missed then is newer than the first of those pairings. A code nobody scanned connected
  # nothing, so there is nothing to miss after it.
  def first_opened(known)
    known.filter_map { |pairing| pairing['coverage'] || (pairing['started_at'] if pairing['opened']) }.first
  end

  def keep(inbox, pairings)
    Redis::Alfred.with { |conn| conn.set(key(inbox), pairings.to_json, ex: TTL.to_i) }
  end

  def pairings(inbox)
    raw = Redis::Alfred.with { |conn| conn.get(key(inbox)) }
    return [] if raw.blank?

    JSON.parse(raw).select { |pairing| Time.zone.parse(pairing['started_at']) > TTL.ago }
  end

  def key(inbox)
    "WHATSAPP::PAIRINGS::#{inbox.id}"
  end
end

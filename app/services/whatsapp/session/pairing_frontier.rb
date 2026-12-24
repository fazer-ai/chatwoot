# Up to when the inbox was receiving before it went offline.
#
# The history a phone volunteers comes with a pairing: WhatsApp types it bootstrap, recent and
# full, and sends none of it on a plain reconnect. What the inbox missed is whatever is newer
# than the last message it received before it dropped. Inbound::Coverage read when a slice
# lands cannot say that: live messages resume before the dump does, and the first one moves
# the coverage past the whole outage.
#
# So the coverage is read when the session drops and when a pairing starts, and kept. The
# value kept does not move afterwards, not even when a reply that failed during the outage is
# sent again and gets its id then.
#
# The oldest coverage kept in the last month decides. A drop can end in a plain reconnect,
# which brings no dump, a pairing can end before its dump was delivered, and nothing says for
# certain when the last slice was filed: they are independent jobs in no order. Looking back
# too far costs little, since what the inbox received in between is already there and is not
# filed twice.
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
    return if channel.inbox.nil?

    previous = channel.provider_connection.to_h
    incoming = incoming.to_h.stringify_keys
    if previous['connection'] == 'open'
      session_dropped(channel.inbox) unless incoming['connection'] == 'open' || offering?(incoming)
    elsif offering?(incoming) && !offering?(previous)
      keep(channel.inbox, Whatsapp::Session::Inbound::Coverage.watermark(channel.inbox))
    end
  end

  def known?(inbox)
    entries(inbox).any?
  end

  # Nil when nothing is known, and for the first pairing of an inbox that had received nothing.
  def read(inbox)
    coverage = entries(inbox).filter_map { |entry| entry['coverage'] }.first
    coverage && Time.zone.parse(coverage)
  end

  def offering?(connection)
    connection.values_at(*ISSUED_KEYS).any?(&:present?)
  end

  # One a day is enough, since the oldest decides, and it keeps a session that flaps from
  # asking the messages every time. An inbox that never received a live message was at least
  # listening from its pairing on.
  def session_dropped(inbox)
    last = entries(inbox).last
    return if last && last['coverage'] && Time.zone.parse(last['at']).today?

    paired_at = last ? Time.zone.parse(last['at']) : Time.current
    keep(inbox, Whatsapp::Session::Inbound::Coverage.watermark(inbox) || paired_at)
  end

  # Codes nobody scans come here too, so an entry replaces the one with the same coverage.
  def keep(inbox, coverage)
    coverage = coverage&.iso8601(6)
    kept = entries(inbox).reject { |entry| entry['coverage'] == coverage }
    kept << { 'at' => Time.current.iso8601(6), 'coverage' => coverage }
    Redis::Alfred.with { |conn| conn.set(key(inbox), kept.to_json, ex: TTL.to_i) }
  end

  def entries(inbox)
    raw = Redis::Alfred.with { |conn| conn.get(key(inbox)) }
    return [] if raw.blank?

    JSON.parse(raw).select { |entry| Time.zone.parse(entry['at']) > TTL.ago }
  end

  def key(inbox)
    "WHATSAPP::PAIRING_FRONTIER::#{inbox.id}"
  end
end

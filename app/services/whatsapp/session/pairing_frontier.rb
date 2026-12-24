# Up to when the inbox was receiving before its last pairing.
#
# The history a phone volunteers comes with a pairing: WhatsApp types it bootstrap, recent and
# full, and sends none of it on a plain reconnect. What the inbox missed is whatever is newer
# than the last message it received before the pairing. Inbound::Coverage read when a slice
# lands cannot say that: live messages resume before the dump does, and the first one moves
# the coverage past the whole outage.
#
# So the moment a pairing starts is kept, and the coverage is read as of then. A session
# offering a QR or a pairing code is receiving nothing, which makes that moment safe to use
# however late, split or out of order the slices are.
#
# A pairing that ends before its dump was delivered leaves the outage unrecovered, and the
# next one has to look back past it. So every pairing since the last delivered dump is kept,
# and the oldest one with coverage behind it decides.
#
# In Redis, like HistoryAnchors. Losing it costs a cut and never a message: a caller that does
# not know the pairing does not cut the `recent` part.
module Whatsapp::Session::PairingFrontier
  TTL = 30.days
  # Attempts, not dumps: a code nobody scans counts too. The oldest are the ones that matter.
  MAX_STARTS = 10
  ISSUED_KEYS = %w[qr_data_url pairing_code].freeze

  module_function

  # Called with every connection state about to be written, under the channel's lock. Only the
  # first QR or code of an attempt starts a pairing: the ones that replace it say nothing new.
  # One that lands on an open session is late, and what the inbox received since would count
  # as received before.
  def observe(channel, incoming)
    previous = channel.provider_connection.to_h
    return if previous['connection'] == 'open' || offering?(previous)
    return unless offering?(incoming.to_h.stringify_keys)

    pairing_started(channel.inbox) if channel.inbox
  end

  # The phone finished sending the recent part, so the next pairing starts from its own
  # coverage. The slices of this one still read the starts already kept.
  def dump_delivered(inbox)
    Redis::Alfred.with { |conn| conn.set(delivered_key(inbox), '1', ex: TTL.to_i) }
  end

  def known?(inbox)
    starts(inbox).any?
  end

  # Nil when the pairing is not known, and when the inbox had received nothing before it.
  # Asked for every slice of a dump that has hundreds, and what was received before a past
  # moment does not change, so the answer is kept for as long as the pairing is the same.
  def read(inbox)
    starts = starts(inbox)
    return if starts.empty?

    pairing, frontier = kept_answer(inbox)
    return frontier && Time.zone.parse(frontier) if pairing == starts.last.iso8601(6)

    oldest_coverage(inbox, starts).tap { |found| keep_answer(inbox, starts.last, found) }
  end

  def oldest_coverage(inbox, starts)
    starts.lazy.filter_map { |start| Whatsapp::Session::Inbound::Coverage.watermark(inbox, before: start) }.first
  end

  def kept_answer(inbox)
    raw = Redis::Alfred.with { |conn| conn.get(answer_key(inbox)) }
    raw.present? ? JSON.parse(raw) : []
  end

  def keep_answer(inbox, pairing, frontier)
    Redis::Alfred.with { |conn| conn.set(answer_key(inbox), [pairing.iso8601(6), frontier&.iso8601(6)].to_json, ex: TTL.to_i) }
  end

  def offering?(connection)
    connection.values_at(*ISSUED_KEYS).any?(&:present?)
  end

  def pairing_started(inbox)
    Redis::Alfred.with do |conn|
      kept = conn.get(delivered_key(inbox)) ? [] : starts(inbox)
      kept = kept.first(MAX_STARTS - 1) << Time.current
      conn.set(starts_key(inbox), kept.map { |start| start.iso8601(6) }.to_json, ex: TTL.to_i)
      conn.del(delivered_key(inbox))
    end
  end

  def starts(inbox)
    raw = Redis::Alfred.with { |conn| conn.get(starts_key(inbox)) }
    return [] if raw.blank?

    JSON.parse(raw).map { |start| Time.zone.parse(start) }.select { |start| start > TTL.ago }
  end

  def starts_key(inbox)
    "WHATSAPP::PAIRING_STARTS::#{inbox.id}"
  end

  def answer_key(inbox)
    "WHATSAPP::PAIRING_FRONTIER::#{inbox.id}"
  end

  def delivered_key(inbox)
    "WHATSAPP::PAIRING_DUMP_DELIVERED::#{inbox.id}"
  end
end

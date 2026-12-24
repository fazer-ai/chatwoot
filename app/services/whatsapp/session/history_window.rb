# How far back the automatic import reaches.
#
# With standing consent on (the inbox's `history_sync`), every pairing files the archive the
# phone volunteers, and the phone volunteers all of it: one pairing measured in production
# carried months of conversations, about six thousand import batches that kept the instance
# busy for half an hour in the middle of the working day. Most of that archive is never
# read, and the part that is read is the last few days.
#
# So the volunteered archive is cut at a window, per inbox. Two things are never cut:
#
#   the gap       what arrived while the inbox was not receiving (Inbound::Coverage, read
#                 as of the pairing by PairingFrontier) is work nobody has seen, whatever
#                 its age.
#   an answer     the reply to a request somebody made from a thread asks for exactly the
#                 older messages, so it is filed whole.
#
# A group is cut like any chat. Its archive is also what lists it in the inbox's Groups tab and
# names it, so a group with nothing inside the window is registered without filing any of it.
#
# What the window leaves out is still on the phone, and the request inside the thread
# fetches it on demand.
#
# Cut before the import is queued rather than inside it: the cost of a large dump is the
# number of batches it queues as much as the rows it writes.
module Whatsapp::Session::HistoryWindow
  DEFAULT_DAYS = 7
  KEY = 'history_sync_days'.freeze

  module_function

  def days(config)
    config.to_h[KEY] || DEFAULT_DAYS
  end

  def cutoff(channel, now: Time.current)
    now - days(channel.provider_config).days
  end

  # Where the gap starts for a pairing dump. The coverage read now is what is left when the
  # pairing is not known or found the inbox with nothing received.
  def gap_start(inbox, watermark)
    Whatsapp::Session::PairingFrontier.read(inbox) || watermark
  end

  # Whether a volunteered message makes it in. Without a time it cannot be placed on either
  # side, so it is kept and the importer decides as it did before. `cutoff` nil means no
  # window: everything the archive rules let through.
  def keep?(sent_at, watermark:, cutoff:)
    return true if sent_at.nil?
    return true if watermark.present? && sent_at > watermark

    cutoff.present? && sent_at >= cutoff
  end

  # The settings page writes a positive whole number or nothing. A zero, a negative or a
  # string would otherwise either drop every archive or none without saying so.
  def valid_setting?(config)
    value = config.to_h[KEY]
    value.nil? || (value.is_a?(Integer) && value.positive?)
  end
end

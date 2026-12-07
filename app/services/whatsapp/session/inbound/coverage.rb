# When this inbox was last known to be receiving.
#
# History arrives as one undifferentiated pile, and the two halves of it want opposite
# treatment. Messages that piled up while the connection was down were never seen by
# anybody, because the system that would have shown them was off: those belong in the
# queue on Monday morning. Everything older was lived somewhere else and is being filed
# here for reference, so it belongs in the archive.
#
# The boundary is not age. A conversation from two hours ago that an agent already
# answered is history; a message from Saturday that nobody saw is work. What separates
# them is whether the inbox was covering the channel when it arrived, and the inbox knows
# that: the newest message it holds is the last moment it can prove it was listening.
#
# WhatsApp draws the same line itself, incidentally. Its history sync is typed, and
# `RECENT` means exactly "what arrived while this device was offline" as opposed to the
# bootstrap dump. Uazapi does not pass the type through (the frames carry `messages`,
# `chats` or `labels` and nothing else), so the line is redrawn here from what we hold.
module Whatsapp::Session::Inbound::Coverage
  module_function

  # Nil when the inbox has never stored a provider message, which is a first connection:
  # nothing predates coverage that has not also predated the inbox, so the whole import is
  # archive. That is also what keeps a freshly paired inbox from opening a year of threads.
  #
  # Only messages that came from the provider count. An agent's private note or a status
  # activity says the *dashboard* was in use, not that the channel was up, and a note
  # typed on Monday would otherwise date the coverage past the weekend that was missed.
  #
  # `created_at` rather than the provider timestamp in `content_attributes`: an imported
  # message is written with its original date, so the column stays the same clock for both
  # kinds of row, and it is a column rather than a jsonb key. Live traffic puts the two
  # within seconds of each other, which is the precision this boundary needs.
  #
  # Imported rows are excluded, and that is what makes the boundary hold still. They are
  # dated to when they were sent, so a gap message from Saturday is newer than the line it
  # was just measured against: with them counted, the second frame of the same sync reads
  # the first frame's own writes as coverage and files the rest of the weekend as archive.
  # It is also the truer reading. The column says when this inbox was covering the
  # channel, and a message filed after the fact is evidence of an import, not of an inbox
  # that was listening.
  #
  # Group messages are kept in the system inbox (Whatsapp::Groups::SystemInbox), and those this
  # inbox delivered live, or sent, count for it there: a number whose live traffic is only a group
  # was listening all the same. A message another inbox delivered says that inbox was listening,
  # and one sent through another number (Whatsapp::Groups::SendAs) went out while that number was
  # connected, so neither counts for this one.
  def watermark(inbox)
    [own_watermark(inbox), group_watermark(inbox)].compact.max
  end

  def own_watermark(inbox)
    inbox.messages
         .where.not(source_id: nil)
         .where.not(Import::IMPORTED_SQL)
         .where(delivered_by_another_inbox.eq(nil))
         .where(sent_via_inbox_id: [nil, inbox.id])
         .maximum(:created_at)
  end

  def group_watermark(inbox)
    system_inbox = Whatsapp::Groups::SystemInbox.find(inbox.account)
    return if system_inbox.nil?

    delivered = delivered_by_another_inbox
    Message.where(inbox_id: system_inbox.id)
           .where.not(source_id: nil)
           .where.not(Import::IMPORTED_SQL)
           .where(delivered.eq(inbox.id.to_s).or(delivered.eq(nil).and(Message.arel_table[:sent_via_inbox_id].eq(inbox.id))))
           .maximum(:created_at)
  end

  # How long the boundary a history frame read stays known to the live path: longer than an import
  # waits in the queue, and short enough not to outlive the reconnect it belongs to. Counted from each
  # frame, never extended.
  GAP_TTL = 6.hours

  # The boundary a history frame of the inbox read before its jobs were queued (#1052). The live
  # message of a new group can be filed before the job importing the gap, and the group it shows is
  # kept from this boundary, as the import would have kept it (Whatsapp::Groups::AutoShow): which
  # runs first does not decide what is kept. Each frame's reading is kept for GAP_TTL from that frame
  # and the earliest one still kept is the boundary: live traffic of another chat between two frames
  # of one reconnect moves the later frames' reading past the gap the first one queued, and a second
  # reconnect keeps its own reading after the first one's is forgotten. A request for older messages
  # reads coverage after the reconnect, so it is not a gap's boundary and is not recorded. Without the
  # record (expired, or Redis lost), the group is kept from its live message, losing the gap and
  # keeping nothing else.
  def record_gap!(inbox, watermark)
    return if watermark.blank?

    Redis::Alfred.with do |conn|
      conn.zadd(gap_key(inbox), Time.now.to_f, watermark.to_f.to_s)
      conn.expire(gap_key(inbox), GAP_TTL.to_i)
    end
  end

  def gap_boundary(inbox)
    readings = Redis::Alfred.with do |conn|
      conn.zremrangebyscore(gap_key(inbox), '-inf', Time.now.to_f - GAP_TTL.to_i)
      conn.zrange(gap_key(inbox), 0, -1)
    end
    earliest = readings.map(&:to_f).min
    Time.zone.at(earliest) if earliest
  end

  def gap_key(inbox) = "WHATSAPP::GAP_BOUNDARY::#{inbox.id}"

  # The relay marker, read off the column the way `store` keeps it (an encoded JSON string).
  def delivered_by_another_inbox
    stored = Arel::Nodes::InfixOperation.new('#>>', Message.arel_table[:content_attributes], Arel::Nodes.build_quoted('{}'))
    document = Arel::Nodes::NamedFunction.new('CAST', [stored.as('jsonb')])
    Arel::Nodes::InfixOperation.new('->>', document, Arel::Nodes.build_quoted(Whatsapp::Groups::Admission::DELIVERED_BY))
  end

  # True when the message arrived after the inbox stopped covering the channel: nobody
  # has had the chance to read it, so it is late mail rather than history.
  def gap?(message, watermark)
    return false if watermark.blank?

    message.sent_at > watermark
  end
end

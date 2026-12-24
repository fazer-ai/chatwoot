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
# WhatsApp does not draw this line for us. Its history sync is typed, but every type a
# phone volunteers belongs to a pairing, and `RECENT` carries old archive beside what
# arrived while the device was offline (#1199). So the line is drawn here from what we hold.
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
  #
  # `before` reads it as of an earlier moment (Whatsapp::Session::PairingFrontier).
  def watermark(inbox, before: nil)
    [own_messages(inbox), group_messages(inbox)].compact.filter_map do |messages|
      messages = messages.where(created_at: ...before) if before
      messages.maximum(:created_at)
    end.max
  end

  def own_messages(inbox)
    inbox.messages
         .where.not(source_id: nil)
         .where.not(Import::IMPORTED_SQL)
         .where(delivered_by_another_inbox.eq(nil))
         .where(sent_via_inbox_id: [nil, inbox.id])
  end

  def group_messages(inbox)
    system_inbox = Whatsapp::Groups::SystemInbox.find(inbox.account)
    return if system_inbox.nil?

    delivered = delivered_by_another_inbox
    Message.where(inbox_id: system_inbox.id)
           .where.not(source_id: nil)
           .where.not(Import::IMPORTED_SQL)
           .where(delivered.eq(inbox.id.to_s).or(delivered.eq(nil).and(Message.arel_table[:sent_via_inbox_id].eq(inbox.id))))
  end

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

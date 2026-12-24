# What a stored row records about the message besides its body: where it came from, who
# WhatsApp says wrote it, what it was quoting, and -- when there is no body -- why.
#
# Extracted from MessageWriter, which had grown past the class-length metric by carrying
# both this and the writing itself. The recovery path reads the same builder, so a
# placeholder that later receives its message settles under exactly the attributes the
# writing path would have given it.
class Whatsapp::Session::Inbound::MessageAttributes
  # Marks an imported file whose bytes did not come with the dump. Not a verdict on the
  # file, so a later delivery of the same message that carries its reference fills it in.
  # Its own key rather than an `unsupported_reason`: a reason says the row is a placeholder
  # for a message it failed to read, which an edit is allowed to settle, and a new caption
  # is no answer to a file that is still missing.
  HISTORY_MEDIA = 'history_media'.freeze

  # Unsupported for good, as opposed to an imported file that is still waiting for its bytes.
  # A history card whose header is gone is marked apart (`media_unavailable`), since the
  # card itself still reads.
  def self.given_up?(message)
    attributes = message.content_attributes || {}
    return true if attributes['media_unavailable'].present?

    attributes['is_unsupported'].present? && attributes[HISTORY_MEDIA].blank?
  end

  # `relay` is set for a group message, filed in the group's conversation in the account's system
  # inbox (Whatsapp::Groups::Relay): it is read as the account sees it, and it names the inbox
  # that delivered it, which is where its file is fetched.
  # `via` is the inbox of the thread being written to. The inbox delivering this copy is that
  # one or a relay's, and is kept with a file the import defers.
  def initialize(inbound:, imported: false, relay: nil, via: nil)
    @inbound = inbound
    @imported = imported
    @relay = relay
    @via = via
  end

  def source_inbox = @relay&.delivered_by || @via

  def to_h
    origin.merge(quote, body, delivery, hd_pair).compact
  end

  def incoming?
    @relay.nil? ? inbound.incoming? : @relay.incoming
  end

  # The inbox of another of the account's numbers that wrote a group message (Whatsapp::Groups::Relay).
  def sent_via_inbox_id
    @relay&.sent_via&.id unless incoming?
  end

  # A rich card with no text and no media header renders as an empty bubble, which is
  # what the unsupported flag exists for.
  #
  # So is an imported file that came with no reference to its bytes. On the live path a
  # media message without one is followed by `media.download_failed`, which is what asks
  # for the file again; nothing follows a message out of a history dump, so the row would
  # be a bubble waiting forever for a file nobody is going to fetch.
  def unsupported?
    return true if content_type == 'unsupported'
    return true if imported && unfetchable_media?

    content_type == 'rich' && content.preview_text.blank? && content.media.blank?
  end

  private

  attr_reader :inbound, :imported

  def content = inbound.content
  def content_type = content&.wire_type

  def delivery
    return @relay.replica_stamp if @relay&.replica?

    { Whatsapp::Groups::Admission::DELIVERED_BY => @relay&.delivered_by&.id }
  end

  # Kept for an HD copy written before its standard copy, everywhere but in the system inbox, where the
  # two are not joined.
  def hd_pair
    return {} unless inbound.hd_copy? && (@relay.nil? || @relay.replica?)

    { Whatsapp::Session::Inbound::HdPair::PARENT_ID => inbound.association.parent_id }
  end

  # A card with readable text stays a card: only its header is missing, and marking the whole
  # row unsupported would hide the text and buttons it does have.
  def unfetchable_media?
    return false if content_type == 'rich' && content.preview_text.present?

    media = Whatsapp::Session::Inbound::MessageWriter.media_in(inbound)
    media.present? && media.ref.blank?
  end

  def origin
    {
      external_created_at: inbound.timestamp && (inbound.timestamp / 1000),
      # An outgoing message stored without a sender was written on the phone, not by an
      # agent; the dashboard needs a name to show in the bubble, and `human_response?`
      # needs the flag to count the reply as one, so it clears `waiting_since` and
      # registers a first response like an agent's own message would. Anything Chatwoot
      # itself sent was matched by its reserved id and never reaches this writer.
      external_echo: (true unless incoming?),
      external_sender_name: ('WhatsApp' unless incoming?),
      # Who WhatsApp says wrote this, kept as WhatsApp names them rather than as whichever
      # contact row happens to hold them today. A deletion's key names an author and the
      # comparison has to survive an agent editing the contact's phone or a merge
      # rewriting it, both of which move what the contact answers to without moving who
      # wrote the message.
      external_author: author_identity,
      referral: inbound.referral.presence,
      # Not the same statement as `external_created_at`, which every session message
      # carries: this one says the row was filed after the fact, which is what a report
      # excluding backfilled traffic, or a bubble explaining an old date, has to read.
      imported: (true if imported),
      # The archive half of an import, as opposed to the gap: history nobody is waiting on,
      # which the dashboard may show when somebody asked for it but never alerts about.
      # Read off the level the importer writes it under, which is where that is decided.
      history_archive: (true if imported && Import::SilentWrite.archive?)
    }
  end

  # What the message quotes. A question asked from a catalog quotes a product, and its
  # quoted_id (product_inquiry_<id>) names no message: following it would draw a "quoted
  # message not found" box over every such question. The product, empty or not, is the quote.
  def quote
    return { quoted_product: inbound.quoted_product.to_h } if inbound.quoted_product

    { in_reply_to_external_id: quoted_source_id }
  end

  # The row that was kept, when the quote names the other copy of a photo sent in HD.
  def quoted_source_id
    Whatsapp::Session::Inbound::HdPair.surviving_id(@via, inbound.quoted_id.presence, chat: inbound.chat)
  end

  # What the row says about a body it does not have, and what a later fetch would need to
  # build the attachment the body was.
  def body
    {
      is_unsupported: (true if unsupported?),
      # Why there is no body, which is what says whether the message can still turn up.
      # `is_unsupported` cannot: a media download that gave up raises the same flag on a
      # message that arrived perfectly well.
      unsupported_reason: (content.reason if content_type == 'unsupported'),
      # What arrived in the body's place, for whoever investigates the placeholder later.
      unsupported_detail: (content.detail if content_type == 'unsupported'),
      rich: (content.to_content_attribute if content_type == 'rich')
    }.merge(history_file)
  end

  # What a history file whose bytes did not come needs to be asked for later. The header of
  # a card with readable text counts too: the card is not marked unsupported, but the header
  # is still worth asking for.
  def history_file
    file = pending_media
    pending = imported && file.present?
    {
      # The key is HISTORY_MEDIA, spelled out so the hash keeps one syntax.
      history_media: (true if pending),
      pending_media: file,
      # The chat the file is asked for under: the provider files a history message in the
      # chat the event named, which for a direct chat is not always the address the
      # contact was resolved to (see Whatsapp::Session::HistoryMedia.chat_for).
      pending_chat: (inbound.chat&.to_h if pending),
      # Whenever a descriptor is written, imported or not: a live placeholder that recovers a
      # file without a reference is fetched later too, and only through the session that saw it.
      pending_media_inbox: (source_inbox&.id if file.present?)
    }
  end

  # Both namespaces, because WhatsApp names the same person by phone in one event and by
  # LID in the next, and a reader has to be able to answer in whichever the question
  # arrives in. Absent when the event named nobody, which a direct chat's own message can
  # be: there the chat is the author and nothing else has to say so.
  def author_identity
    party = inbound.sender
    return if party.blank?

    { 'phone' => party.phone, 'lid' => party.lid }.compact.presence
  end

  # What the file was, for a media message whose bytes did not come with it.
  #
  # The provider says on the `media.download_failed` that follows whether they can still
  # be fetched, and by then this row is the only place the file's own description
  # survives: the event that carried it does not come again, and there is no attachment
  # to read it off. Without it a recoverable file could be asked for and then not
  # attached, because nothing would know what kind of attachment to build.
  #
  # Only what a later fetch reads. The caption is already this message's content and the
  # preview is a data URI worth kilobytes, so neither is copied into a column nothing
  # renders from.
  def pending_media
    media = Whatsapp::Session::Inbound::MessageWriter.media_in(inbound)
    return if media.nil? || media.ref.present?

    Whatsapp::Session::Model::Content::Media.new(
      kind: media.kind, mime: media.mime, filename: media.filename, voice_note: media.voice_note,
      video_note: media.video_note
    ).to_h
  end
end

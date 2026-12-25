# The files of a photo or video sent in HD whose copies share one row (Whatsapp::Session::Inbound::HdPair),
# when a history brought them: the copy with no row of its own leaves what its file needs to be asked for
# on the row it joined, and the inbox's drain (Whatsapp::Session::HistoryMedia) fetches it with the row's.
module Whatsapp::Session::HistoryMediaCopies
  # On the row, by the id of each copy: what its file was, and the chat and inbox to ask for it under. Apart
  # from `pending_media`, which is the row's own copy's and stands for a row with no file at all.
  KEY = 'hd_pair_history'.freeze

  module_function

  def pending(message)
    waiting(message).reject { |copy_id, _| Whatsapp::Session::Inbound::HdPair.settled?(message, copy_id) }
  end

  # Every file the row still has to gain, as MediaFetchJob takes them, the HD one first: once it is there,
  # the standard one is not downloaded.
  def to_fetch(message)
    files = pending(message)
    files = files.merge(message.source_id => own_file(message)) if own_file_pending?(message)
    files.sort_by { |copy_id, _| Whatsapp::Session::Inbound::HdPair.hd_copy?(message, copy_id) ? 0 : 1 }
         .map { |copy_id, file| [*file.values_at('media', 'chat', 'inbox_id'), *(copy_id unless copy_id == message.source_id)] }
  end

  def await(message, inbound, inbox:)
    media = Whatsapp::Session::Inbound::MessageWriter.media_in(inbound)
    copy = { 'media' => media.to_h.except('thumbnail'), 'chat' => inbound.chat&.to_h, 'inbox_id' => inbox&.id }
    write(message) { |copies| copies.merge(inbound.id => copy) }
    Whatsapp::Session::HistoryMedia.track(message)
  end

  # A copy the provider will not hand over is not asked for again.
  def forget(message, copy_id)
    write(message) { |copies| copies.except(copy_id) } if waiting(message).key?(copy_id)
  end

  # The row's attributes once the file of `copy_id` is on it, or one another inbox of the group got. When that is the standard file, on a row whose
  # own HD one still waits for the drain, that one goes on waiting as a copy: the row is no longer one without
  # a file, which is what its own mark says.
  def after_file(message, copy_id = nil)
    copies = waiting(message).except(copy_id)
    copies = copies.merge(message.source_id => own_file(message)) if own_hd_file_waits?(message, copy_id)
    message.content_attributes.merge(KEY => copies.presence).compact
  end

  def own_file_pending?(message)
    attributes = message.content_attributes || {}
    attributes[Whatsapp::Session::Inbound::MessageAttributes::HISTORY_MEDIA].present? &&
      attributes['pending_media'].present? && !Whatsapp::Session::Inbound::HdPair.settled?(message, message.source_id)
  end

  def waiting(message) = message.content_attributes.to_h[KEY].to_h

  def own_hd_file_waits?(message, copy_id)
    copy_id != message.source_id && Whatsapp::Session::Inbound::HdPair.hd_copy?(message, message.source_id) && own_file_pending?(message)
  end

  def own_file(message)
    history_media = Whatsapp::Session::HistoryMedia
    { 'media' => message.content_attributes['pending_media'], 'chat' => history_media.chat_for(message),
      'inbox_id' => history_media.pending_inbox_id(message) }
  end

  # Bookkeeping, so written without announcing an update nobody can see.
  def write(message)
    message.with_lock do
      attributes = message.content_attributes.merge(KEY => yield(waiting(message)).presence).compact
      message.update_columns(content_attributes: attributes) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end

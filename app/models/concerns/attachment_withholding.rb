# An attachment taken out of its conversation on purpose, keeping the file. See #withhold!.
module AttachmentWithholding
  extend ActiveSupport::Concern

  WITHHELD_META_KEY = 'withheld'.freeze
  WITHHELD_BLOB_KEY = 'withheld'.freeze

  included do
    # The withheld file keeps an owner, so the blob is never left unattached: a purge of the same blob
    # from another attachment (an email forward shares it) stops at the foreign key while this row
    # holds it. `dependent: false` keeps the bytes when this row goes with its conversation.
    has_one_attached :withheld_file, dependent: false

    before_save :keep_withheld_record, unless: :withholding?
  end

  def withheld?
    meta.to_h.key?(WITHHELD_META_KEY)
  end

  def withheld_record
    meta.to_h[WITHHELD_META_KEY]
  end

  # Takes the file out of the conversation and keeps it. The blob moves from `file` to `withheld_file`,
  # so the blob and the stored object stay on every storage service, and the blob is marked so that
  # the addresses already handed out for it stop serving it (config/initializers/withheld_blobs.rb).
  # The meta written about the content (a transcription, a description) moves into the record, out of
  # reach of every reader of `meta`. The record names the blob and its checksum.
  #
  # Returns false when the attachment was already withheld, which leaves the first record.
  def withhold!(actor)
    with_lock do
      next false if withheld?

      withholding { take_file_out(actor) }
      # A new version for the message, so a snapshot of it queued before this one cannot bring the file
      # back in a dashboard, and its update event goes out from here. The message itself did not change.
      message.touch # rubocop:disable Rails/SkipsModelValidations
      true
    end
  end

  private

  def take_file_out(actor)
    blob = file.attached? ? file.blob : nil
    record = new_withheld_record(actor, blob).merge('meta' => meta.to_h)
    # Directly, so the upload checks of a file that is leaving (a size limit lowered since) cannot stop it.
    update_columns(meta: { WITHHELD_META_KEY => record }, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    return unless blob

    # The blob carries its own copy of the record, naming where it came from: a contact deleting the
    # message, or anyone deleting the conversation, removes this row, and the blob outlives it.
    blob.update!(metadata: blob.metadata.merge(WITHHELD_BLOB_KEY => record.except('meta').merge(origin)))
    # Not `withheld_file.attach`, which saves this row and would run the upload checks on the file
    # that is leaving.
    ActiveStorage::Attachment.create!(name: 'withheld_file', record: self, blob: blob)
    file.detach
  end

  def withholding
    @withholding = true
    yield
  ensure
    @withholding = false
  end

  def withholding?
    @withholding == true
  end

  # Only #withhold! writes the record. Once it is there the meta no longer changes, so an ordinary
  # meta write (a transcription arriving late) cannot erase it or bring the content back, and a meta
  # sent by a caller cannot claim a withholding that never happened.
  def keep_withheld_record
    stored = attribute_in_database(:meta).to_h
    if stored.key?(WITHHELD_META_KEY)
      self.meta = stored
    elsif meta.to_h.key?(WITHHELD_META_KEY)
      self.meta = meta.to_h.except(WITHHELD_META_KEY)
    end
  end

  # Nothing that came from the file goes out: no url (an external one included), no meta, and none of
  # the record either, since this payload also reaches the contact.
  def withheld_event_data
    base_data.merge(meta: {}, withheld: true, data_url: '', thumb_url: '')
  end

  def origin
    { 'account_id' => account_id, 'conversation_id' => message.conversation_id, 'message_id' => message_id, 'attachment_id' => id }
  end

  def new_withheld_record(actor, blob)
    {
      'at' => Time.current.iso8601,
      'by_type' => actor.class.polymorphic_name,
      'by_id' => actor.id,
      'blob_id' => blob&.id,
      'checksum' => blob&.checksum
    }
  end
end

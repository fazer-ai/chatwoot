# An attachment whose file was taken out of the conversation on purpose, keeping the file. See #withhold!.
module WithholdableAttachment
  extend ActiveSupport::Concern

  included do
    has_one :withholding, class_name: 'AttachmentWithholding', dependent: nil, inverse_of: false

    before_save :keep_withheld_attachment_empty, if: :content_change_on_existing_row?
    validate :file_not_withheld, on: :create
  end

  def withheld?
    withheld_at.present?
  end

  # Whatever holds a file of its own, whatever the type a provider gave it (an Instagram story reply
  # keeps its download as `ig_story`). A location or a contact card has nothing to withhold.
  def withholdable?
    file.attached?
  end

  # Takes the file out of the conversation and keeps it. The file moves to an AttachmentWithholding,
  # under a new blob identity (see #reidentified), which owns it from then on and holds the record:
  # who, when, the blob and its checksum, and what the
  # attachment said about the file (its meta, its external url, its type). The attachment keeps only
  # `withheld_at` and becomes a fallback, so nothing that reads attachments by type (transcription,
  # history for a model, uploads to other channels) reaches it again.
  #
  # The row is written directly: the upload checks of a file that is leaving (a size limit lowered
  # since) must not stop it.
  #
  # Returns false when it was already withheld, which leaves the first record, nil when it holds no file
  # to withhold, and :shared when something else also holds the same blob, since withholding refuses the
  # blob everywhere. All decided under the lock, so concurrent calls answer as
  # sequential ones do.
  #
  # The message is locked before the attachment, the order deleting a message takes, so the two never
  # wait on each other.
  def withhold!(actor)
    message.with_lock do
      lock!
      next false if withheld?
      next nil unless withholdable?

      # The blob row is locked before its holders are read: a new attachment of it (a forward) checks the
      # foreign key with a share lock on that row, so it waits for this decision and cannot slip in
      # between the check and the move.
      ActiveStorage::Blob.lock.find(file.blob.id)
      next :shared if blob_held_outside_account?

      take_file_out(actor)
      # A new version for the message, so a snapshot of it queued earlier cannot bring the file back in
      # a dashboard; its update event goes out from here. The message itself did not change.
      message.touch # rubocop:disable Rails/SkipsModelValidations
      true
    end
  end

  private

  # Withholding refuses the blob for everyone, so it goes ahead only when nothing else holds it: another
  # attachment (an email forward, another inbox, another account) or an avatar would lose a file the
  # caller may have no authority over. The one holder allowed is a withholding of this same account,
  # left by an earlier attachment that shared the blob.
  def blob_held_outside_account?
    others = ActiveStorage::Attachment.where(blob_id: file.blob.id).where.not(id: file.attachment.id)
    own_withholdings = others.where(record_type: AttachmentWithholding.name,
                                    record_id: AttachmentWithholding.where(account_id: account_id).select(:id))
    others.where.not(id: own_withholdings.select(:id)).exists?
  end

  def take_file_out(actor)
    blob = file.blob
    kept = reidentified(blob)
    record = create_withholding_record(actor, kept, blob)
    ActiveStorage::Attachment.create!(name: 'file', record: record, blob: kept)
    # rubocop:disable Rails/SkipsModelValidations
    update_columns(withheld_at: Time.current, file_type: :fallback, meta: {}, external_url: nil, updated_at: Time.current)
    # rubocop:enable Rails/SkipsModelValidations
  end

  # Every address ever handed out for the file names its blob by id (a signed id), so the blob row is
  # replaced by a new one pointing at the same stored object: same key, same checksum, no byte moves.
  # From the commit on, no old address resolves, on this code, on a process still running the previous
  # release, or after a rollback of the app. Withholdings of this account that already held the blob
  # (the only other holders #withhold! lets through) move to the new row too, so the old id is retired
  # in every case. Thumbnails and previews made from the file are derived content: their rows go in this
  # transaction, so no lookup reaches them from the commit on, and their stored objects are deleted by a
  # job after the commit, by service and key, so a rollback leaves nothing half deleted and a storage
  # error is retried.
  def reidentified(blob)
    held_by = take_holders_off(blob)
    file.detach
    drop_derived_files(blob)
    attributes = blob.attributes.except('id')
    ActiveStorage::Blob.where(id: blob.id).delete_all
    ActiveStorage::Blob.create!(attributes).tap { |kept| move_holders(held_by, blob, kept) }
  end

  # Only the rows read here, under the blob lock: anything else holding the blob makes its row delete
  # fail on the foreign key, and the withholding rolls back instead of taking a file from its owner.
  def take_holders_off(blob)
    holders = ActiveStorage::Attachment.where(blob_id: blob.id).where.not(id: file.attachment.id).to_a
    ActiveStorage::Attachment.where(id: holders.map(&:id)).delete_all
    holders.map { |holder| [holder.name, holder.record_type, holder.record_id] }
  end

  def move_holders(held_by, blob, kept)
    held_by.each do |name, record_type, record_id|
      ActiveStorage::Attachment.create!(name: name, record_type: record_type, record_id: record_id, blob: kept)
    end
    AttachmentWithholding.where(blob_id: blob.id).update_all(blob_id: kept.id) # rubocop:disable Rails/SkipsModelValidations
  end

  def drop_derived_files(blob)
    derived = ActiveStorage::Attachment.where(record_type: ActiveStorage::VariantRecord.name, record_id: blob.variant_records.select(:id))
                                       .or(ActiveStorage::Attachment.where(record_type: ActiveStorage::Blob.name, record_id: blob.id))
    derived_blobs = ActiveStorage::Blob.where(id: derived.select(:blob_id)).to_a
    derived.delete_all
    ActiveStorage::VariantRecord.where(blob_id: blob.id).delete_all
    ActiveStorage::Blob.where(id: derived_blobs.map(&:id)).delete_all
    derived_blobs.group_by(&:service_name).each do |service_name, blobs|
      ActiveRecord.after_all_transactions_commit { WithheldDerivedFilesCleanupJob.perform_later(service_name, blobs.map(&:key)) }
    end
  end

  def create_withholding_record(actor, kept, original)
    AttachmentWithholding.create!(
      account_id: account_id, conversation_id: message.conversation_id, message_id: message_id, attachment_id: id,
      blob_id: kept.id, original_blob_id: original.id, checksum: kept.checksum, withheld_by: actor,
      original_file_type: file_type, original_external_url: external_url, original_meta: meta.to_h
    )
  end

  def content_change_on_existing_row?
    persisted? && (will_save_change_to_meta? || will_save_change_to_external_url? || will_save_change_to_file_type?)
  end

  # A write prepared before the file was withheld (a transcription arriving late) must not put the
  # content back. The state is read from the database, not from this instance, which may predate it,
  # and under the row lock, so a withholding still in flight is waited for instead of missed.
  def keep_withheld_attachment_empty
    return if self.class.lock.where(id: id).pick(:withheld_at).blank?

    restore_attributes(%w[meta external_url file_type withheld_at])
    self.meta = {}
    self.external_url = nil
  end

  # A file that was withheld does not come back through a new attachment, whatever path hands its
  # blob over (a forward, a signed blob id from a direct upload).
  def file_not_withheld
    return unless file.attached? && AttachmentWithholding.blob_withheld?(file.blob.id)

    errors.add(:file, 'was withheld')
  end

  # Nothing that came from the file goes out: no url, no meta. The record is not here either, since
  # this payload also reaches the contact.
  def withheld_event_data
    base_data.merge(meta: {}, withheld: true, data_url: '', thumb_url: '')
  end
end

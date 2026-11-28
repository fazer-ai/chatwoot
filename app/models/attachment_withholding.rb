# The record of a file taken out of its conversation (Attachment#withhold!), and the owner of that file
# from then on. It is kept apart from the attachment on purpose: no meta write reaches it, no payload
# publishes it, and it outlives the message and the conversation, so a contact deleting the message
# does not take the record or the file with it. It goes when the account is deleted, or when someone
# destroys it on purpose, and the file goes with it.
class AttachmentWithholding < ApplicationRecord
  belongs_to :account
  belongs_to :withheld_by, polymorphic: true

  # While this record exists, a purge of the same blob through another attachment (an email forward
  # shares it) stops at the foreign key.
  has_one_attached :file, dependent: false

  # The file goes with the record. This row is what keeps the old addresses refused, so the blob row goes
  # in the same transaction: from the commit on, no address resolves to anything. The stored object is
  # deleted after the commit; if that step never runs, what is left is bytes no address reaches.
  before_destroy :forget_blob
  after_destroy_commit :delete_stored_file

  enum :original_file_type, Attachment.file_types, prefix: :original

  # The blob whose every address stops being served (config/initializers/withheld_blobs.rb).
  def self.blob_withheld?(blob_id)
    blob_id.present? && exists?(blob_id: blob_id)
  end

  # Whether the blob still exists and is not withheld, in a single read.
  def self.blob_servable?(blob_id)
    ActiveStorage::Blob.where(id: blob_id).where.not(id: where.not(blob_id: nil).select(:blob_id)).exists?
  end

  private

  def forget_blob
    blob = file.blob
    return if blob.blank?

    file_attachment.delete
    # A blob another attachment still holds (an email forward shares it) stays with that owner, and is
    # looked at again after the commit, when that owner may be gone too.
    transaction(requires_new: true) { blob.destroy }
    @deleted_blob = blob
  rescue ActiveRecord::InvalidForeignKey
    @shared_blob = blob
  end

  def delete_stored_file
    @deleted_blob&.delete
    @shared_blob&.purge unless @shared_blob.nil? || @shared_blob.attachments.exists?
  end
end

# The record of a file taken out of its conversation (Attachment#withhold!), and the owner of that file
# from then on. It is kept apart from the attachment on purpose: no meta write reaches it, no payload
# publishes it, and it outlives the message and the conversation, so a contact deleting the message
# does not take the record or the file with it. It goes when the account is deleted, or when someone
# destroys it on purpose, and the file goes with it.
class AttachmentWithholding < ApplicationRecord
  belongs_to :account
  belongs_to :withheld_by, polymorphic: true

  # While this record exists, a purge of the same blob through another attachment (an email forward
  # shares it) stops at the foreign key. The file goes with the record, purged right after the commit and
  # not by a later job: this row is what keeps the old addresses refused, so the bytes must not outlive it.
  has_one_attached :file, dependent: false

  before_destroy { @blob_to_purge = file.blob }
  after_destroy_commit { @blob_to_purge&.purge }

  enum :original_file_type, Attachment.file_types, prefix: :original

  # The blob whose every address stops being served (config/initializers/withheld_blobs.rb).
  def self.blob_withheld?(blob_id)
    blob_id.present? && exists?(blob_id: blob_id)
  end
end

# The record of a file taken out of its conversation (Attachment#withhold!), and the owner of that file
# from then on. It is kept apart from the attachment on purpose: no meta write reaches it, no payload
# publishes it, and it outlives the message, so a contact deleting the message does not take the record
# or the file with it. Deleting the file is a deliberate purge of this record's blob.
class AttachmentWithholding < ApplicationRecord
  belongs_to :account
  belongs_to :withheld_by, polymorphic: true

  # `dependent: false`: this record is the evidence, and destroying it must never purge the bytes. While
  # it exists, a purge of the same blob through another attachment (an email forward shares it) stops at
  # the foreign key.
  has_one_attached :file, dependent: false

  enum :original_file_type, Attachment.file_types, prefix: :original

  # The blob whose every address stops being served (config/initializers/withheld_blobs.rb).
  def self.blob_withheld?(blob_id)
    blob_id.present? && exists?(blob_id: blob_id)
  end
end

# An attachment passed as an existing blob's signed id is accepted only when the blob is unattached
# (a fresh direct upload) or already attached inside the same account, the rule upstream applies to
# message attachments, macros and automation rules (Attachment#file_blob_within_account).
module AccountScopedAttachment
  extend ActiveSupport::Concern

  included do
    validate :attachment_blob_within_account, if: -> { attachment_changes['attachment']&.attachable.is_a?(String) }
  end

  private

  def attachment_blob_within_account
    errors.add(:attachment, :invalid) unless AccountBlobFinder.new(account).accessible?(attachment.blob)
  end
end

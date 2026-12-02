# An attachment passed as an existing blob's signed id is accepted only when the blob is unattached
# (a fresh direct upload) or already attached inside the same account, the rule upstream applies to
# message attachments, macros and automation rules (Attachment#file_blob_within_account).
module AccountScopedAttachment
  extend ActiveSupport::Concern

  class_methods do
    def validates_attachment_within_account(name)
      validate(if: -> { attachment_changes[name.to_s]&.attachable.is_a?(String) }) do
        errors.add(name, :invalid) unless AccountBlobFinder.new(attachment_owner_account).accessible?(public_send(name).blob)
      end
    end
  end

  private

  def attachment_owner_account
    is_a?(Account) ? self : account
  end
end

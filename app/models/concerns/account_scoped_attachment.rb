# An attachment passed as an existing blob's signed id is accepted only when the blob is unattached
# (a fresh direct upload) or already attached inside the same account, the rule upstream applies to
# message attachments, macros and automation rules (Attachment#file_blob_within_account).
module AccountScopedAttachment
  extend ActiveSupport::Concern

  class_methods do
    def validates_attachment_within_account(name)
      validate(if: -> { attachment_changes[name.to_s]&.attachable.is_a?(String) }) do
        blob = public_send(name).blob
        errors.add(name, :invalid) unless attached_only_here?(blob) || AccountBlobFinder.new(attachment_owner_account).accessible?(blob)
      end
    end
  end

  private

  # Sending back the blob this record already holds (a form resubmitting the current logo) is not
  # reuse. It matters for Account, which AccountBlobFinder cannot place in an account because the
  # table has no account_id.
  def attached_only_here?(blob)
    persisted? && blob.attachments.none? { |attachment| attachment.record_type != self.class.polymorphic_name || attachment.record_id != id }
  end

  def attachment_owner_account
    is_a?(Account) ? self : account
  end
end

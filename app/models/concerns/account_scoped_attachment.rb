# An attachment passed as an existing blob's signed id is accepted only when the blob is unattached
# (a fresh direct upload) or already attached inside the same account, the rule upstream applies to
# message attachments, macros and automation rules (Attachment#file_blob_within_account).
module AccountScopedAttachment
  extend ActiveSupport::Concern

  class_methods do
    def validates_attachment_within_account(name)
      validate(if: -> { attachment_changes[name.to_s].try(:attachable).is_a?(String) }) do
        errors.add(name, :invalid) unless blob_within_account?(public_send(name).blob)
      end
    end
  end

  private

  # AccountBlobFinder#accessible?, minus this record's own attachment. Sending back the blob this
  # record already holds (a form resubmitting the current logo) is not reuse, and Account could not
  # pass the finder's rule anyway: the table has no account_id, so a blob attached to an Account
  # always reads as attached outside.
  def blob_within_account?(blob)
    others = blob.attachments.reject { |attachment| attachment.record_type == self.class.polymorphic_name && attachment.record_id == id }
    others.group_by(&:record_type).none? { |record_type, attachments| attached_outside_account?(record_type, attachments.map(&:record_id)) }
  end

  def attached_outside_account?(record_type, record_ids)
    model = record_type.safe_constantize
    return true unless model&.column_names&.include?('account_id')

    model.where(id: record_ids).where(model.arel_table[:account_id].is_distinct_from(attachment_owner_account&.id)).exists?
  end

  def attachment_owner_account
    is_a?(Account) ? self : account
  end
end

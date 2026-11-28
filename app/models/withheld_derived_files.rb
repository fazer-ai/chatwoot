# The thumbnails and previews made from a file, and the ones made from those (a representation of a
# thumbnail, which the Slack upload lookup can process), as one tree. Withholding the file retires the
# whole tree: the rows go leaf first inside the transaction, and the stored objects are deleted after the
# commit by WithheldDerivedFilesCleanupJob.
class WithheldDerivedFiles
  def initialize(blob)
    @links = []
    @blobs = []
    frontier = [blob.id]
    until frontier.empty?
      rows = links_from(frontier).pluck(:id, :blob_id)
      @links.concat(rows.map(&:first))
      frontier = rows.map(&:last).uniq - @blobs.map(&:id)
      @blobs.concat(ActiveStorage::Blob.where(id: frontier).to_a)
    end
    @parents = [blob.id] + @blobs.map(&:id)
  end

  # A derived blob that a record outside the tree also holds (another message sent a thumbnail by its
  # signed id) is not this file's to retire.
  def held_elsewhere?
    ActiveStorage::Attachment.where(blob_id: @blobs.map(&:id)).where.not(id: @links).exists?
  end

  def retire!
    ActiveStorage::Attachment.where(id: @links).delete_all
    ActiveStorage::VariantRecord.where(blob_id: @parents).delete_all
    ActiveStorage::Blob.where(id: @blobs.map(&:id)).delete_all
    @blobs.group_by(&:service_name).each do |service_name, blobs|
      ActiveRecord.after_all_transactions_commit { WithheldDerivedFilesCleanupJob.perform_later(service_name, blobs.map(&:key)) }
    end
  end

  private

  def links_from(blob_ids)
    ActiveStorage::Attachment.where(record_type: ActiveStorage::VariantRecord.name,
                                    record_id: ActiveStorage::VariantRecord.where(blob_id: blob_ids).select(:id))
                             .or(ActiveStorage::Attachment.where(record_type: ActiveStorage::Blob.name, record_id: blob_ids))
  end
end

# Gives every WhatsApp group replica row (Whatsapp::Groups::Replicas, #1128) its own text and file
# back, and removes the shared records (GroupMessageContent): what a version without replicas reads,
# and what rolling back the migration that created them needs (CreateGroupMessageContents#down).
#
# A row takes the record's text. A row other than the file's holder gets its own copy of the file,
# downloaded and stored again, so deleting one row later never removes another's. Each record is
# done under its lock, so a delivery filing at the same time waits for it. Safe to run again: a
# record already done no longer exists.
class Whatsapp::Groups::ReplicaMaterialize
  def initialize(scope: GroupMessageContent.all)
    @scope = scope
  end

  # The number of records materialized.
  def perform
    count = 0
    @scope.find_each do |record|
      materialize(record)
      count += 1
    end
    count
  end

  private

  def materialize(record)
    record.with_lock do
      holder = record.attachments_message
      record.messages.find_each { |row| detach(row, record, holder) }
      record.destroy!
    end
  end

  def detach(row, record, holder)
    # rubocop:disable Rails/SkipsModelValidations
    row.update_columns(content: record.content, processed_message_content: record.processed_message_content, group_message_content_id: nil)
    # rubocop:enable Rails/SkipsModelValidations
    return if holder.nil? || holder.id == row.id

    holder.attachments.each { |file| copy(file, row) }
  end

  def copy(file, row)
    copied = row.attachments.new(file.attributes.except('id', 'message_id', 'created_at', 'updated_at'))
    blob = file.file.blob if file.file.attached?
    copied.file.attach(io: StringIO.new(blob.download), filename: blob.filename.to_s, content_type: blob.content_type) if blob
    copied.save!
  end
end

# A reply sent from a WhatsApp group replica joins the group's shared content when the provider
# confirms the send (#1186).
#
# The reply is created with no WhatsApp id, so there is nothing to share it by until then. The echo the
# account's other numbers receive can come before the confirmation or after it: whichever row is first
# creates the record, and both end up pointing at it. Only a `source_id` going from blank to present is
# a confirmation. One given at creation by an API client is the caller's word (#1158).
module MessageGroupContent::Confirmation
  extend ActiveSupport::Concern

  included do
    before_update :join_group_content, if: :confirmed_in_group?
  end

  private

  def confirmed_in_group?
    will_save_change_to_source_id? && source_id_in_database.blank? && group_message?
  end

  def join_group_content
    leave_failed_send if group_shared?
    record = GroupMessageContent.for!(group_contact: conversation.contact, source_id: source_id, attributes: own_group_text)
    self.group_message_content = record
    record.previously_new_record? ? mark_group_edit(record) : join_echo(record)
    MessageGroupContent::SHARED_COLUMNS.each { |column| self[column] = nil }
    claim_sent_file(record)
  end

  # A reply sent again (Retry clears its id), or moved to replicas before it had one, points at the
  # content of an id that is not this one. It leaves with its text and its file. Whichever of the two
  # sides does not hold the file gets a copy, on the same blob: this row, or another replica that did get
  # the failed send.
  def leave_failed_send
    record = group_message_content
    record.with_lock do
      next if record.attachments_message_id.nil?
      next copy_files(record.attachments_message, self) unless record.attachments_message_id == id

      heir = record.messages.where.not(id: id).order(:id).first
      record.update!(attachments_message_id: heir&.id)
      copy_files(self, heir) if heir
    end
    leave_group_content
  end

  def copy_files(holder, message)
    Attachment.where(message_id: holder).find_each do |file|
      copy = file.dup
      copy.message = message
      copy.file.attach(file.file.blob) if file.file.attached?
      copy.save!
    end
  end

  # The echo came first. The sender's text replaces the echo's, which is only WhatsApp's rendering of it,
  # unless the message was edited or deleted since. What the other replicas already know about the
  # message comes to this row, and a deletion made here while the send was in flight goes to them.
  def join_echo(record)
    flags = record.revoke_flags
    @group_revoke = { 'deleted' => true } if deleted?
    mark_group_edit(record) if deleted? || !(record.edited? || flags.key?('deleted'))
    note_group_text_change(record)
    follow_group_state(record, flags)
  end

  def own_group_text
    { content: self[:content], processed_message_content: self[:processed_message_content] }
  end

  def mark_group_edit(record)
    record.update!(own_group_text.merge(group_edit_watermark(record)))
  end

  # One file for every replica: the sender's, which is the original. The copy an echo brought goes, in
  # the same transaction, so there is no moment with no file and the bytes are purged only after the
  # commit. A deleted message has none.
  def claim_sent_file(record)
    mine = Attachment.where(message_id: id)
    return drop_group_files(record, [id, record.attachments_message_id]) if deleted?
    return if record.attachments_message_id == id || mine.none?

    drop_group_files(record, record.attachments_message_id)
    record.update!(attachments_message_id: id)
  end

  def drop_group_files(record, holder_ids)
    Attachment.where(message_id: holder_ids).find_each(&:destroy!)
    association(:attachments).reset
    @group_text_change ||= {} if record.messages.where.not(id: id).exists?
  end
end

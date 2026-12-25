# The one file a group message's replicas show, held by one of their rows, when the message is a photo or
# video sent in HD (Whatsapp::Session::Inbound::HdPair): the HD file takes the place of the standard one for
# all of them, whichever inbox downloaded each.
module MessageGroupContent::SharedFile
  extend ActiveSupport::Concern

  # Whether another replica already stored the file of this message.
  def group_file_stored?
    return false if source_id.blank? || !Whatsapp::Groups::Replicas.conversation?(conversation)

    GroupMessageContent.find_for_row(self, group_contact: conversation.contact)&.attachments_message_id.present?
  end

  # Held while a downloaded file is attached, so two inboxes' downloads of the same message see each other:
  # yields under the record's lock, and makes the row that got a file its holder before the lock goes. Nothing
  # is attached to a message the account deleted through another inbox, which this row may not have been told.
  # Answers what the block did.
  def with_group_file_lock
    return yield unless group_shared? && group_message_content

    record = group_message_content.lock!
    return if record.revoke_flags.key?('deleted')

    record.update!(attachments_message_id: nil) if attachments.none?
    attached = yield
    record.update!(attachments_message_id: id) if record.attachments_message_id.nil? && Attachment.exists?(message_id: id)
    attached
  end

  private

  # The standard copy says what the HD one came without, and either can be the first to arrive.
  def give_missing_text(record, text)
    return if text[:content].blank? || record.content.present? || record.edited? || record.revoke_flags.key?('deleted')

    record.update!(text)
    note_group_text_change(record)
  end

  def hd_file_over_standard?(record)
    held = Attachment.where(message_id: record.attachments_message_id).to_a
    pair = Whatsapp::Session::Inbound::HdPair
    held.none? { |file| pair.hd_file?(file) } && Attachment.where(message_id: id).any? { |file| pair.hd_file?(file) }
  end

  def take_group_file_over(record)
    Attachment.where(message_id: record.attachments_message_id).find_each(&:destroy!)
    record.update!(attachments_message_id: id)
  end
end

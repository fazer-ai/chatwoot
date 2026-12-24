# A group message an inbox first stored with nothing to show (#1186, #1188): one it could not decrypt yet, or
# a photo whose download failed. Such a row stays out of the group's shared content
# (MessageGroupContent#group_message?) and joins it once it can be shown, by its own text or by the file
# another inbox got.
module MessageGroupContent::RecoveredRow
  extend ActiveSupport::Concern

  included do
    before_update :join_recovered_row, if: :recovered_row?
    after_commit :take_stored_group_file, on: %i[create update],
                                          if: -> { saved_change_to_content_attributes? && failed_download? && !written_by_client }
    after_update_commit :show_failed_downloads, if: -> { saved_change_to_source_id? && source_id.present? && group_shared? }
  end

  private

  def recovered_row?
    !group_shared? && !deleted? && content_attributes_in_database.to_h['is_unsupported'].present? && group_message?
  end

  def join_recovered_row
    @recovered_by_edit = is_edited && will_save_change_to_content?
    record = GroupMessageContent.for!(group_contact: conversation.contact, source_id: source_id, attributes: own_group_text)
    @group_revoke = content_attributes.to_h.slice(*MessageGroupContent::REVOKE_FLAGS).compact_blank.presence
    flags = record.revoke_flags
    self.group_message_content = record
    take_recovered_edit(record) if is_edited && !flags.key?('deleted')
    follow_group_state(record, flags)
    MessageGroupContent::SHARED_COLUMNS.each { |column| self[column] = nil }
    share_recovered_file(record)
  end

  # The text is the record's, unless what made this row readable is an edit the record does not have.
  def take_recovered_edit(record)
    return mark_group_edit(record) if record.previously_new_record?
    return if record.edited? && (record.edited_at.nil? || stale_group_edit?(record))

    record.update!(own_group_text.merge(edited_at: edited_at, previous_content: record.previous_content || record.content || ''))
    note_group_text_change(record)
  end

  def share_recovered_file(record)
    mine = Attachment.where(message_id: id)
    return if mine.none?
    return record.update!(attachments_message_id: id) if record.attachments_message_id.nil?

    mine.find_each(&:destroy!)
    association(:attachments).reset
  end

  # The rows whose own download failed before this one had the file, whether or not they had joined the
  # record by then: the file is theirs now.
  def show_failed_downloads
    return if attachments.none?

    Message.where(conversation_id: conversation.contact.conversations.select(:id), source_id: source_id,
                  group_message_content_id: [nil, group_message_content_id])
           .where.not(id: id).select(&:failed_download?).each(&:show_failed_download)
  end

  # A row stored as failed when another inbox already had the file (history filed after the fact carries no
  # bytes), or whose download gave up while another inbox stored it. After the commit, so that of this row
  # and a file arriving at once, one sees the other. On a copy, since this row has its own change to announce.
  def take_stored_group_file
    Message.find(id).show_failed_download if group_file_stored?
  end

  public

  def show_failed_download
    marks = ['is_unsupported', Whatsapp::Session::Inbound::MessageAttributes::HISTORY_MEDIA]
    with_lock { update!(content_attributes: content_attributes.to_h.except(*marks)) if failed_download? }
    Whatsapp::Session::Inbound::ChatList.refresh(conversation)
  end

  # A row of the group whose own download gave up. Not one that never had a file to fetch, nor one still
  # waiting for its message, whose own delivery completes it (Inbound::MessageWriter#reconcile).
  def failed_download?
    attributes = content_attributes.to_h
    attributes['is_unsupported'].present? && attributes.values_at('unsupported_reason', 'is_masked', 'is_view_once').none?(&:present?)
  end
end

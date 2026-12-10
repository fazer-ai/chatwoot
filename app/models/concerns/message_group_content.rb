# A WhatsApp group replica's row reads its content from the group's one GroupMessageContent (#1128).
#
# The writers of a group message do not know about it: a row created in a replica conversation with
# a WhatsApp id (`share_group_content!`, a before_create callback) moves its content,
# `processed_message_content`, content attributes and file into the group's record, or points at
# the record another replica already created, and keeps only what belongs to the row itself
# (ROW_ATTRIBUTES). Every read goes through the record while the row's own column is empty.
#
# Changes follow who makes them. An edit or a deletion that arrives from WhatsApp (no person acting,
# `Current.user` empty) is the group's: it is written in the record, and every other row pointing at
# it announces the update. The row that received it keeps the new body in its own column too, so
# its own update and edit events go out unchanged. A person deleting the message in one replica
# changes only that row, which stops pointing at the record and keeps the deletion as its own.
module MessageGroupContent # rubocop:disable Metrics/ModuleLength
  extend ActiveSupport::Concern

  # Attributes about this row rather than about the message: the replica's own ids, the account
  # author stamp, send bookkeeping and failures.
  ROW_ATTRIBUTES = %w[in_reply_to account_author_inbox_id pending_source_id external_error deleted
                      group_delivered_by_inbox_id history_media pending_media_inbox].freeze
  SHARED_COLUMNS = %w[content processed_message_content].freeze

  class_methods do
    # A search predicate on the message's text that also finds a group replica's row by the text its
    # GroupMessageContent holds. `operator` is what follows the column (`ILIKE :search`).
    def content_search_sql(operator)
      shared = "SELECT group_message_contents.id FROM group_message_contents WHERE group_message_contents.content #{operator}"
      "(messages.content #{operator} OR messages.group_message_content_id IN (#{shared}))"
    end
  end

  included do
    prepend Readers
    belongs_to :group_message_content, optional: true, inverse_of: :messages

    before_create :share_group_content!, if: :group_content_shareable?
    before_update :route_group_content_change, if: :group_shared?
    before_destroy :hand_off_group_content, prepend: true, if: :group_shared?
    after_create :claim_group_file, if: -> { @group_file_holder }
    after_destroy_commit :drop_orphan_group_content, if: :group_shared?
    after_update_commit :announce_group_content_change, if: -> { @group_content_changed }
    after_update_commit :drop_left_group_content, if: -> { @left_group_content_id }
  end

  # Written into a group replica by another of the account's numbers (Whatsapp::Groups::Replicas).
  def account_echo?
    incoming? && Whatsapp::Groups::Replicas.account_echo?(self)
  end

  private

  # A group message arriving in a replica, with the WhatsApp id it is shared by. Never a reaction,
  # which stays a row of its own, nor an activity line or a private note.
  def group_content_shareable?
    return false if group_shared? || source_id.blank? || private? || activity? || reaction_row?

    Whatsapp::Groups::Replicas.conversation?(conversation)
  end

  def reaction_row?
    self[:content_attributes].to_h['is_reaction'].present?
  end

  def share_group_content!
    own = self[:content_attributes].to_h
    record = GroupMessageContent.for!(
      group_contact: conversation.contact, source_id: source_id,
      attributes: { content: self[:content], processed_message_content: self[:processed_message_content],
                    content_attributes: own.except(*ROW_ATTRIBUTES) }
    )
    self.group_message_content = record
    @group_attributes_merged = false
    SHARED_COLUMNS.each { |column| self[column] = nil }
    self[:content_attributes] = own.slice(*ROW_ATTRIBUTES)
    adopt_group_file(record)
  end

  # The first row to carry the file holds it for every replica. A row created with a file the
  # record already has (two inboxes fetched it at once) drops its copy.
  def adopt_group_file(record)
    files = association(:attachments).target
    return if files.empty?

    if record.attachments_message_id.nil?
      @group_file_holder = true
    else
      association(:attachments).reset
    end
  end

  def claim_group_file
    @group_file_holder = false
    claim_group_file!
  end

  public

  # Called when a file is attached to this row, at its creation or later (Attachment, through
  # AttachmentGroupContent): the first row with a file holds it for every row of the record, and a
  # second copy, fetched by another replica at the same time, is dropped.
  def claim_group_file!
    record = group_message_content
    return true if record.nil?

    record.with_lock do
      next true if record.attachments_message_id == id
      next record.update!(attachments_message_id: id) if record.attachments_message_id.nil? || record.attachments_message.nil?

      false
    end
  end

  private

  def route_group_content_change
    return unless group_content_changing?

    Current.user.nil? ? write_group_content_change : leave_group_content
  end

  # The body, or what the attributes say about the message (an edit, a revoke by its author), as
  # opposed to the row's own bookkeeping.
  def group_content_changing?
    return true if will_save_change_to_content? || will_save_change_to_processed_message_content?

    record = group_message_content
    record.present? && content_attributes.to_h.except(*ROW_ATTRIBUTES) != record.content_attributes.to_h
  end

  # From WhatsApp: the group's record takes the change, and the other rows announce it.
  def write_group_content_change
    record = group_message_content
    record.update!(content: content, processed_message_content: processed_message_content,
                   content_attributes: record.content_attributes.to_h.merge(content_attributes.to_h.except(*ROW_ATTRIBUTES)))
    @group_content_changed = true
  end

  # A person changing this replica's row: the row keeps its own content and file and stops reading
  # the group's record.
  def leave_group_content
    attrs = content_attributes.to_h
    hand_off_group_content
    @left_group_content_id = group_message_content_id
    self[:content_attributes] = attrs
    self.group_message_content_id = nil
  end

  # This row holds the file: another row pointing at the same record takes it, under the record's
  # lock. With no other row, the file stays with this one.
  def hand_off_group_content
    record = group_message_content
    return if record.nil?

    record.with_lock do
      next unless record.attachments_message_id == id

      heir = record.messages.where.not(id: id).order(:id).first
      Attachment.where(message_id: id).update_all(message_id: heir.id) if heir # rubocop:disable Rails/SkipsModelValidations
      record.update!(attachments_message_id: heir&.id)
    end
    association(:attachments).reset
  end

  def drop_orphan_group_content
    drop_group_content_if_unused(group_message_content_id)
  end

  def drop_left_group_content
    record_id = @left_group_content_id
    @left_group_content_id = nil
    drop_group_content_if_unused(record_id)
  end

  def drop_group_content_if_unused(record_id)
    record = GroupMessageContent.find_by(id: record_id)
    return if record.nil?

    record.with_lock { record.destroy! unless Message.unscoped.exists?(group_message_content_id: record.id) }
  end

  def announce_group_content_change
    @group_content_changed = false
    changes = previous_changes
    group_message_content.messages.where.not(id: id).find_each do |sibling|
      Rails.configuration.dispatcher.dispatch(Events::Types::MESSAGE_UPDATED, Time.zone.now, message: sibling, previous_changes: changes)
    end
  end
end

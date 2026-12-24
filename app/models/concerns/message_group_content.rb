# A WhatsApp group replica's row reads its text and file from the group's one GroupMessageContent
# (#1128).
#
# The writers of a group message do not know about it: a row created in a replica conversation with
# a WhatsApp id (`share_group_content!`, a before_create callback) moves its content and
# `processed_message_content` into the group's record, or points at the record another replica
# already created, and the first row with a file holds it for every row. The attributes stay on each
# row: they carry what each replica knows about its own delivery (import, relay, failures, replies),
# and every query that reads them looks at the row.
#
# Changes follow what they are. A new body (an edit, a revoke, a recovered placeholder) is the
# message's: it is written in the record, and every other row pointing at it announces the update. So is
# a person deleting what the account sent, since WhatsApp takes it off every phone. A person deleting
# somebody else's message in one replica changes only that row, which keeps its text and stops pointing
# at the record.
#
# That the message was edited or revoked is also the message's, and is kept on each row, where the
# queries and the API read it: a change is copied to the other rows once (`spread_group_change`), and a
# row that joins later is given what the others have (`follow_group_state`).
#
# A reply sent from a replica joins at the provider's confirmation (MessageGroupContent::Confirmation).
module MessageGroupContent # rubocop:disable Metrics/ModuleLength
  extend ActiveSupport::Concern

  SHARED_COLUMNS = %w[content processed_message_content].freeze
  # How many shared contents a search lists by id before it leaves them to a subquery.
  SHARED_MATCHES_LISTED = 1000
  # How WhatsApp marks a message its author revoked (`deleted`, the account's number) or a contact
  # deleted for everyone (`deleted_by_contact`).
  REVOKE_FLAGS = %w[deleted deleted_by_contact].freeze
  # How a row says its message was edited.
  EDIT_MARKS = %w[is_edited previous_content edited_at].freeze

  class_methods do
    # A search predicate on the message's text that finds a group replica's row by the text its
    # GroupMessageContent holds, which is the row's text while it points there. `operator` is what
    # follows the column (`ILIKE :search`), `binds` its values, the shared side limited to the account.
    #
    # The matching shared contents are looked up first, because Postgres uses no text index for an `OR`
    # with an `IN (subquery)`: it reads every message of the account (#1170). Listed as ids, or left out
    # when none match, both sides use their index. Past SHARED_MATCHES_LISTED the term is common, and
    # the subquery, which Postgres hashes, is the cheaper form.
    def content_search_sql(operator, account_id:, **binds)
      matches = sanitize_sql_array([operator, binds])
      own = "messages.group_message_content_id IS NULL AND messages.content #{matches}"
      shared = GroupMessageContent.where(account_id: account_id).where("group_message_contents.content #{matches}")
      ids = shared.limit(SHARED_MATCHES_LISTED + 1).pluck(:id)
      return "(#{own})" if ids.empty?

      ids = [shared.select(:id).to_sql] if ids.size > SHARED_MATCHES_LISTED
      "((#{own}) OR messages.group_message_content_id IN (#{ids.join(', ')}))"
    end

    # A message column in SQL as the readers see it: a shared text is the record's while the row points
    # at one (a WhatsApp group replica's), any other column the row's.
    def column_text_sql(column)
      return "messages.#{column}" unless SHARED_COLUMNS.include?(column.to_s)

      "COALESCE((SELECT group_message_contents.#{column} FROM group_message_contents " \
        "WHERE group_message_contents.id = messages.group_message_content_id), messages.#{column})"
    end
  end

  included do
    prepend Readers
    belongs_to :group_message_content, optional: true, inverse_of: :messages

    before_create :share_group_content!, if: :group_content_shareable?
    validate :refuse_retired_group_thread, on: :create
    before_update :note_group_revoke, if: :group_shared?
    before_update :route_group_content_change, if: :group_shared?
    include Confirmation
    include RecoveredRow
    before_destroy :hand_off_group_content, prepend: true, if: :group_shared?
    after_create :claim_group_file, if: -> { @group_file_holder }
    after_destroy_commit :drop_orphan_group_content, if: :group_shared?
    after_update_commit :spread_group_change, if: -> { @group_text_change || @group_revoke }
    after_update_commit :drop_left_group_content, if: -> { @left_group_content_id }
  end

  # Set by Messages::MessageBuilder, which writes every message a dashboard or API client creates. A
  # `source_id` given there is the caller's word, not the provider's, so the row keeps its own text and
  # never reads, fills or rewrites the group's shared content another inbox shows (#1158). A row joins it
  # only when the provider delivers it.
  attr_accessor :written_by_client

  # Written into a group replica by another of the account's numbers (Whatsapp::Groups::Replicas).
  def account_echo?
    incoming? && Whatsapp::Groups::Replicas.account_echo?(self)
  end

  private

  # A group moved to replicas (#1134) keeps its system conversation for a rollback only: nothing new is
  # written there, reply or note, by anyone.
  def refuse_retired_group_thread
    return unless conversation && Whatsapp::Groups::Replicas.retired_thread?(conversation)

    errors.add(:base, I18n.t('errors.whatsapp.group_thread_moved'))
  end

  # A group message arriving in a replica, with the WhatsApp id it is shared by. Never a reaction,
  # which stays a row of its own, nor an activity line or a private note. Nor a placeholder for a
  # message the phone could not read, whose text is not the message's, nor a contact card: a share of
  # several contacts is one row per card under the same WhatsApp id. Nor a row a client wrote
  # (`written_by_client`).
  def group_content_shareable?
    !written_by_client && !group_shared? && group_message?
  end

  def group_message?
    return false if source_id.blank? || private? || activity?
    return false if own_attribute?('is_reaction') || own_attribute?('is_unsupported') || contact_card?

    Whatsapp::Groups::Replicas.conversation?(conversation)
  end

  def own_attribute?(key)
    self[:content_attributes].to_h[key].present?
  end

  def contact_card?
    attachments.any? { |file| file.file_type.to_s == 'contact' }
  end

  def share_group_content!
    record = GroupMessageContent.for!(
      group_contact: conversation.contact, source_id: source_id,
      attributes: { content: self[:content], processed_message_content: self[:processed_message_content] }
    )
    self.group_message_content = record
    SHARED_COLUMNS.each { |column| self[column] = nil }
    follow_group_state(record, record.revoke_flags) unless record.previously_new_record?
    adopt_group_file(record)
  end

  # What the other replicas already know about the message, for a row that joins them: that it was
  # edited, and that it was revoked.
  def follow_group_state(record, flags)
    self.content_attributes = with_revoke_flags(content_attributes.to_h.merge(record.edit_marks), flags)
  end

  # A message the account deleted keeps nothing of what it said (a translation, a card), in any row, as
  # the row it was deleted in (MessagesController#destroy). It is not also one its contact deleted: the
  # inboxes that did not delete it hear the same revoke from WhatsApp as somebody else's.
  def with_revoke_flags(attributes, flags)
    attributes = attributes.merge(flags)
    return attributes if attributes['deleted'].blank?

    attributes.slice('deleted', 'pending_source_id', 'forwarded_message_id', Whatsapp::SplitReplyOrder::KEY,
                     Whatsapp::Groups::Admission::DELIVERED_BY, Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR,
                     Whatsapp::Groups::ReplicaMigration::Copier::MIGRATED_FROM)
  end

  # The first row to carry the file holds it for every replica. A row created with a file the
  # record already has (two inboxes fetched it at once) drops its copy.
  def adopt_group_file(record)
    files = association(:attachments).target
    return if files.empty?

    if record.attachments_message_id.nil? && !deleted?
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
    return follow_group_edit unless will_save_change_to_content? || will_save_change_to_processed_message_content?

    deleted_here? ? leave_group_content : write_group_content_change
  end

  # The same edit delivered by another inbox: the text is already the record's, so what this row read as
  # the text before the edit is the edited one. The record knows the real one.
  def follow_group_edit
    return unless is_edited && will_save_change_to_content_attributes?

    marks = group_message_content.reload.edit_marks
    self.content_attributes = content_attributes.to_h.merge(marks)
  end

  # A person deleting in this replica a message the account did not send, or one WhatsApp never got. A
  # deletion that arrives from WhatsApp (no person acting) is the message's, like an edit, and so is one
  # of the account's own message, which is revoked on WhatsApp (Messages::DeleteOnChannelJob).
  def deleted_here?
    Current.user.present? && content_attributes.to_h['deleted'].present? && (incoming? || source_id.blank?)
  end

  # The message's new text: the record takes it, and the other rows announce it. An edit is ordered
  # against the record's, which any replica may have taken first: an older one changes nothing, and
  # the text before the first edit is the record's, not what this row read after another one's.
  def write_group_content_change
    record = group_message_content
    record.with_lock do
      next keep_group_deletion if record.revoke_flags.key?('deleted')
      next keep_newer_group_edit(record) if stale_group_edit?(record)

      record.update!(SHARED_COLUMNS.index_with { |column| will_save_change_to_attribute?(column) ? self[column] : record.public_send(column) }
                                   .merge(group_edit_watermark(record)))
      self.previous_content = record.previous_content if is_edited && record.previous_content.present?
    end
    note_group_text_change(record)
  end

  # What the other rows are told of the record's change, once this one commits.
  def note_group_text_change(record)
    @group_text_change = record.saved_changes.slice(*SHARED_COLUMNS) if record.saved_changes?
  end

  # The account deleted the message before this change, in whichever replica: an edit that arrives late does
  # not bring it back. The record is asked, since this row may not have been told yet.
  def keep_group_deletion
    restore_attributes(%w[content processed_message_content])
    self.content_attributes = with_revoke_flags(content_attributes.to_h, 'deleted' => true)
  end

  # The record already holds a newer edit: this row shows that one, as edited.
  def keep_newer_group_edit(record)
    restore_attributes(%w[content processed_message_content])
    self.edited_at = record.edited_at
    self.previous_content = record.previous_content
  end

  def stale_group_edit?(record)
    edited_at.present? && record.edited_at.present? && edited_at.to_i < record.edited_at
  end

  # The text before the first edit is never nil once there is an edit: it is what says there was one
  # (GroupMessageContent#edited?). An edit taken back (the provider refused it) or a deleted text leaves
  # none.
  def group_edit_watermark(record)
    return { edited_at: nil, previous_content: nil } unless is_edited

    { edited_at: edited_at.presence&.to_i || record.edited_at, previous_content: record.previous_content || previous_content || '' }
  end

  # This replica's row keeps its own text and stops reading the group's record. A deleted row has no
  # file: whatever it held goes to another row first.
  def leave_group_content
    record = group_message_content
    SHARED_COLUMNS.each { |column| self[column] = record.public_send(column) unless will_save_change_to_attribute?(column) }
    hand_off_group_content
    @left_group_content_id = group_message_content_id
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

  # A revoke is the message's, whichever inbox heard it: every row shows it, and an edit that arrives
  # later through another inbox finds its row revoked.
  def note_group_revoke
    return if deleted_here? || !will_save_change_to_content_attributes?

    self.content_attributes = with_revoke_flags(content_attributes.to_h, {})
    flags = new_revoke_flags
    @group_revoke = flags if flags.any?
  end

  def new_revoke_flags
    before, after = (content_attributes_change_to_be_saved || [{}, {}]).map(&:to_h)
    after.slice(*REVOKE_FLAGS).select { |flag, value| value.present? && before[flag].blank? }
  end

  # Tells every other row what changed in the message. Written without callbacks, because a row's own
  # would spread it again, and announced once per row.
  #
  # The rows are listed under the record's lock: a row joining at the same time either is listed here or
  # finds this row's change already committed.
  def spread_group_change
    changes = @group_text_change
    flags = @group_revoke || {}
    @group_text_change = @group_revoke = nil
    GroupMessageContent.locked_rows(group_message_content_id, except: id).each do |sibling|
      next unless sibling.take_group_change(flags, text_changed: changes.present?) || changes

      # Only what the record changed: the rest of this row's changes (its attributes, its replies) is
      # about this replica, and the other rows' agents may not see this inbox.
      Rails.configuration.dispatcher.dispatch(Events::Types::MESSAGE_UPDATED, Time.zone.now, message: sibling,
                                                                                             previous_changes: changes.to_h)
      sibling.__send__(:reindex_for_search) if sibling.should_index?
    end
  end

  public

  # This row has just got the message's file: the other rows show it too, open conversations included.
  def show_group_file
    rows = GroupMessageContent.locked_rows(group_message_content_id, except: id).reject(&:failed_download?)
    show_failed_downloads
    rows.each(&:announce_group_file)
  end

  def announce_group_file
    announce_group_file_change
    refresh_file_card
  end

  # The conversation's card shows its last message only. The file of an older one (history fetched on
  # demand) leaves it alone: a refresh scrolls the open conversation to its end, away from who is reading.
  def refresh_file_card
    later = conversation.messages.non_activity_messages.where('messages.created_at > ?', created_at)
    Whatsapp::Session::Inbound::ChatList.refresh(conversation) unless later.exists?
  end

  def announce_group_file_change
    # The dashboard drops an update that is not newer than the row it holds.
    update_columns(updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    Rails.configuration.dispatcher.dispatch(Events::Types::MESSAGE_UPDATED, Time.zone.now, message: self, previous_changes: {})
  end

  # Whether another replica already stored the file of this message.
  def group_file_stored?
    return false if source_id.blank? || !Whatsapp::Groups::Replicas.conversation?(conversation)

    GroupMessageContent.where(group_contact_id: conversation.contact_id, source_id: source_id).where.not(attachments_message_id: nil).exists?
  end

  # Whether another row's change to the message, its revoke's `flags` included, changed this one. The
  # record's edit is read under this row's lock, not handed over: of two changes spread at once, the one
  # that writes last must not write what it read before the other. Only a new text takes an edit's marks
  # away, since the record of a message edited before it moved to replicas does not know of the edit.
  def take_group_change(flags, text_changed:)
    with_lock do
      next false unless group_shared?

      kept = content_attributes.to_h
      kept = kept.except(*EDIT_MARKS) if text_changed
      attributes = with_revoke_flags(kept.merge(group_message_content.edit_marks), flags)
      next false if attributes == content_attributes.to_h

      update_columns(content_attributes: attributes, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end

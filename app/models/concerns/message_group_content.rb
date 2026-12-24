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
# message's: it is written in the record, and every other row pointing at it announces the update. A
# person deleting the message in one replica changes only that row, which keeps its text and stops
# pointing at the record.
module MessageGroupContent # rubocop:disable Metrics/ModuleLength
  extend ActiveSupport::Concern

  SHARED_COLUMNS = %w[content processed_message_content].freeze
  # How many shared contents a search lists by id before it leaves them to a subquery.
  SHARED_MATCHES_LISTED = 1000
  # How WhatsApp marks a message its author revoked (`deleted`, the account's number) or a contact
  # deleted for everyone (`deleted_by_contact`).
  REVOKE_FLAGS = %w[deleted deleted_by_contact].freeze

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
    before_destroy :hand_off_group_content, prepend: true, if: :group_shared?
    after_create :claim_group_file, if: -> { @group_file_holder }
    after_destroy_commit :drop_orphan_group_content, if: :group_shared?
    after_update_commit :announce_group_content_change, if: -> { @group_content_changed }
    after_update_commit :drop_left_group_content, if: -> { @left_group_content_id }
    after_update_commit :spread_group_revoke, if: -> { @group_revoke }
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
  def group_content_shareable? # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
    return false if written_by_client || group_shared? || source_id.blank? || private? || activity?
    return false if own_attribute?('is_reaction') || own_attribute?('is_unsupported') || contact_card?

    Whatsapp::Groups::Replicas.conversation?(conversation)
  end

  def own_attribute?(key)
    self[:content_attributes].to_h[key].present?
  end

  def contact_card?
    association(:attachments).target.any? { |file| file.file_type.to_s == 'contact' }
  end

  def share_group_content!
    record = GroupMessageContent.for!(
      group_contact: conversation.contact, source_id: source_id,
      attributes: { content: self[:content], processed_message_content: self[:processed_message_content] }
    )
    self.group_message_content = record
    SHARED_COLUMNS.each { |column| self[column] = nil }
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
    return unless will_save_change_to_content? || will_save_change_to_processed_message_content?

    deleted_here? ? leave_group_content : write_group_content_change
  end

  # A person deleting the message in this replica. A deletion that arrives from WhatsApp (no person
  # acting) is the message's, like an edit.
  def deleted_here?
    Current.user.present? && content_attributes.to_h['deleted'].present?
  end

  # The message's new text: the record takes it, and the other rows announce it. An edit is ordered
  # against the record's, which any replica may have taken first: an older one changes nothing, and
  # the text before the first edit is the record's, not what this row read after another one's.
  def write_group_content_change
    record = group_message_content
    record.with_lock do
      next keep_newer_group_edit(record) if stale_group_edit?(record)

      record.update!(SHARED_COLUMNS.index_with { |column| will_save_change_to_attribute?(column) ? self[column] : record.public_send(column) }
                                   .merge(group_edit_watermark(record)))
      self.previous_content = record.previous_content if is_edited && record.previous_content
    end
    @group_content_changed = record.saved_changes?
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

  def group_edit_watermark(record)
    return {} unless is_edited

    { edited_at: edited_at.presence&.to_i || record.edited_at, previous_content: record.previous_content || previous_content }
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

  # A revoke from WhatsApp (no person acting) is the message's, whichever inbox heard it: every row
  # shows it, and an edit that arrives later through another inbox finds its row revoked.
  def note_group_revoke
    return if Current.user.present? || !will_save_change_to_content_attributes?

    before, after = content_attributes_change_to_be_saved.map(&:to_h)
    flags = after.slice(*REVOKE_FLAGS).select { |flag, value| value.present? && before[flag].blank? }
    @group_revoke = flags if flags.any?
  end

  def spread_group_revoke
    flags = @group_revoke
    @group_revoke = nil
    return if group_message_content.nil?

    group_message_content.messages.where.not(id: id).find_each do |sibling|
      sibling.with_lock { sibling.update!(content_attributes: sibling.content_attributes.to_h.merge(flags)) }
    end
  end

  def announce_group_content_change
    @group_content_changed = false
    # Only what the record changed: the rest of this row's changes (its attributes, its replies) is
    # about this replica, and the other rows' agents may not see this inbox.
    changes = previous_changes.slice(*SHARED_COLUMNS)
    group_message_content.messages.where.not(id: id).find_each do |sibling|
      Rails.configuration.dispatcher.dispatch(Events::Types::MESSAGE_UPDATED, Time.zone.now, message: sibling, previous_changes: changes)
    end
  end
end

# Prepended: the attribute and association readers they wrap are generated on the class.
module MessageGroupContent::Readers
  # Whether this row reads the group's record. False for a row loaded without the column.
  def group_shared?
    has_attribute?(:group_message_content_id) && self[:group_message_content_id].present?
  end

  # The pointer is storage, not part of the message as clients see it. What clients get is the group
  # message the row carries, which the consolidated timeline shows once whatever the number of
  # replicas holding it (Whatsapp::Groups::Consolidation).
  def push_event_data
    data = with_own_message_id(super.except(:group_message_content_id))
    group_shared? ? data.merge(group_content_key: group_content_key) : data
  end

  def webhook_data = with_own_message_id(super)

  # The files as this message shows them.
  def attachments_event_data = with_own_message_id(attachments: attachments.map(&:push_event_data))[:attachments]

  def group_content_key
    "g#{self[:group_message_content_id]}" if group_shared?
  end

  # A replica's unread rows travel with the message, for the group's consolidated list entry.
  def conversation_push_event_data
    data = super
    return data unless Whatsapp::Groups::Consolidation.group_replica?(conversation)

    data.merge(group_unread_keys: Whatsapp::Groups::Consolidation.unread_keys(conversation))
  end

  # Read through the group's record while the row points at it: the record is the message's text for
  # every replica, whichever inbox's delivery last changed it. A value being written to the row is
  # read as written, until the save routes it (MessageGroupContent#route_group_content_change).
  def content
    shared_text? && !attribute_changed?('content') ? group_message_content.content : super
  end

  def processed_message_content
    shared_text? && !attribute_changed?('processed_message_content') ? group_message_content.processed_message_content : super
  end

  # A text written to the row is compared with the group's current text, not with what the row's own
  # column kept from an earlier edit: X taking back "green" after Y wrote "purple" is a change.
  def content=(value)
    align_with_group_text('content')
    super
  end

  # Every save derives it from the text the row read, which another replica may have changed since: with
  # no new text of this row's own, the record's stays.
  def processed_message_content=(value)
    return if shared_text? && !attribute_changed?('content')

    align_with_group_text('processed_message_content')
    super
  end

  # The file is the record's: the row named by `attachments_message_id` holds it.
  def attachments
    holder = group_attachments_holder
    holder ? holder.attachments : super
  end

  def attributes
    return super unless group_shared?

    super.merge('content' => content, 'processed_message_content' => processed_message_content)
  end

  private

  # A shared file is stored on another replica's row, whose id means nothing here.
  def with_own_message_id(data)
    return data if !group_shared? || data[:attachments].blank?

    data.merge(attachments: data[:attachments].map { |file| file&.merge(message_id: id) })
  end

  # Another of the account's numbers writing into a group replica is not the customer
  # (Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR): it reopens nothing, starts no reply wait and
  # triggers no greeting, out-of-office or Captain answer.
  def reopen_conversation
    super unless account_echo?
  end

  def set_waiting_since_on_incoming_message
    super unless account_echo?
  end

  def execute_message_template_hooks
    super unless account_echo?
  end

  # Joining the group's shared content empties the row's own text column, which is not an edit. Nor does the
  # column show the edit that made a row readable, whose text went to the record (RecoveredRow).
  def edited_in_place?
    return true if @recovered_by_edit && previous_changes.key?('group_message_content_id')

    super && !(group_shared? && previous_changes.key?('source_id'))
  end

  def shared_text?
    group_shared? && group_message_content.present?
  end

  def align_with_group_text(column)
    return if !shared_text? || attribute_changed?(column)

    shared = group_message_content.reload.public_send(column)
    return if self[column] == shared

    self[column] = shared
    clear_attribute_changes([column])
  end

  def group_attachments_holder
    return unless group_shared?

    holder = group_message_content&.attachments_message
    holder if holder && holder.id != id
  end
end

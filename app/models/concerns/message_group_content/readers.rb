# Prepended: the attribute and association readers they wrap are generated on the class.
module MessageGroupContent::Readers
  # Whether this row reads the group's record. False for a row loaded without the column.
  def group_shared?
    has_attribute?(:group_message_content_id) && self[:group_message_content_id].present?
  end

  # The pointer is storage, not part of the message as clients see it.
  def push_event_data
    super.except(:group_message_content_id)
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

  def processed_message_content=(value)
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

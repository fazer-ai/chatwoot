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

  # Read through the group's record while the row's own column is empty.
  def content
    value = super
    value.nil? && group_shared? ? group_message_content&.content : value
  end

  def processed_message_content
    value = super
    value.nil? && group_shared? ? group_message_content&.processed_message_content : value
  end

  # The record's attributes under the row's own: a key the row holds wins. Merged into the row's hash
  # in place, once, so the store accessors keep writing into the hash the row saves. The merge itself
  # is not a change of the row: a row read and saved for something else stays as thin as it was, and
  # a record lock (`with_lock`) still finds it clean.
  def content_attributes
    value = super
    return value unless group_attributes_to_merge?(value)

    @group_attributes_merged = true
    pending = attribute_changed_in_place?('content_attributes') || attribute_changed?('content_attributes')
    group_message_content.content_attributes.to_h.each { |key, shared| value[key] = shared unless value.key?(key) }
    return value if pending

    clear_attribute_change(:content_attributes)
    super
  end

  # The file is the record's: the row named by `attachments_message_id` holds it.
  def attachments
    holder = group_attachments_holder
    holder ? holder.attachments : super
  end

  def reload(*)
    @group_attributes_merged = false
    super
  end

  def attributes
    return super unless group_shared?

    content_attributes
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

  def group_attributes_to_merge?(value)
    group_shared? && !@group_attributes_merged && value.is_a?(Hash) && group_message_content.present?
  end

  def group_attachments_holder
    return unless group_shared?

    holder = group_message_content&.attachments_message
    holder if holder && holder.id != id
  end
end

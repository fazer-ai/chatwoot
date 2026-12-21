# Records each change to a conversation's custom attributes as an activity message, so the
# timeline shows who changed which attribute and from what to what. One message per attribute:
# a save that touches two keys leaves two lines, each one readable on its own.
#
# Contact attributes are out of scope: they belong to the contact, not to one conversation.
module CustomAttributeActivityMessageHandler
  extend ActiveSupport::Concern

  ACTIVITY_TYPE = 'conversation_custom_attribute_changed'.freeze
  VALUE_MAX_LENGTH = 200

  included do
    after_update_commit :create_custom_attribute_activities, if: :saved_change_to_custom_attributes?
  end

  private

  def create_custom_attribute_activities
    author = custom_attribute_activity_author
    return if author.blank?

    before, after = previous_changes['custom_attributes'].map { |attributes| (attributes || {}).stringify_keys }
    changed_keys = (before.keys | after.keys).select { |key| custom_attribute_changed?(before[key], after[key]) }
    definitions = custom_attribute_activity_definitions(changed_keys)

    changed_keys.each do |key|
      create_custom_attribute_activity(author, key, before[key], after[key], definitions[key])
    end
  end

  def custom_attribute_changed?(previous_value, value)
    return false if blank_attribute_value?(previous_value) && blank_attribute_value?(value)

    previous_value != value
  end

  # Whoever made the change: the signed-in agent or the agent bot of an API token, the system
  # for an automation or assignment policy, and the contact when the widget sets the value.
  # A write with nobody behind it (a console, an import) leaves no line.
  def custom_attribute_activity_author
    activity_message_owner(determine_user_name) || Current.contact&.name
  end

  def custom_attribute_activity_definitions(keys)
    account.custom_attribute_definitions
           .with_attribute_model('conversation_attribute')
           .where(attribute_key: keys)
           .index_by(&:attribute_key)
  end

  def create_custom_attribute_activity(author, key, previous_value, value, definition)
    change_type = custom_attribute_change_type(previous_value, value)
    content = I18n.t(
      "conversations.activity.custom_attribute.#{change_type}",
      user_name: author,
      attribute_name: definition&.attribute_display_name || key,
      old_value: custom_attribute_display_value(previous_value, definition),
      new_value: custom_attribute_display_value(value, definition)
    )
    activity = { type: ACTIVITY_TYPE, attribute_key: key, previous_value: previous_value, value: value }

    ::Conversations::ActivityMessageJob.perform_later(self, activity_message_params(content, content_attributes: { activity: activity }))
  end

  def custom_attribute_change_type(previous_value, value)
    return 'added' if blank_attribute_value?(previous_value)
    return 'removed' if blank_attribute_value?(value)

    'updated'
  end

  # `false` is a value: an unticked checkbox is still set.
  def blank_attribute_value?(value)
    value.nil? || value == ''
  end

  def custom_attribute_display_value(value, definition)
    return if blank_attribute_value?(value)

    case definition&.attribute_display_type
    when 'checkbox' then I18n.t("conversations.activity.custom_attribute.#{ActiveModel::Type::Boolean.new.cast(value) ? 'yes' : 'no'}")
    when 'date' then custom_attribute_display_date(value)
    else value.to_s.truncate(VALUE_MAX_LENGTH)
    end
  end

  # The sidebar sends the picked day as the agent's local midnight, so the calendar day is the
  # UTC one for the Americas, where the fork's installs are. A value it cannot parse is shown as stored.
  def custom_attribute_display_date(value)
    I18n.l(Time.zone.parse(value.to_s).utc.to_date, format: :custom_attribute)
  rescue ArgumentError, NoMethodError
    value.to_s.truncate(VALUE_MAX_LENGTH)
  end
end

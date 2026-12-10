# The automation condition on the conversation's inbox (#1087). A WhatsApp group's conversation is
# kept in the account's hidden system inbox, which no rule can name, so for it the condition asks
# about the inboxes the conversation is seen through instead: the real ones the group is on in,
# whose number is still in it (GroupAudience.visible_rows), read on every evaluation. The system
# inbox itself never counts. Any other conversation keeps being asked about its own inbox.
#
# The condition is a membership test whatever the operator: equal_to and contains ask whether one
# of those inboxes is in the list, not_equal_to and does_not_contain whether none is. contains and
# does_not_contain are taken here only, since the inbox is an id and the conversation filter's
# ILIKE does not apply to it.
module AutomationRules::InboxCondition
  KEY = 'inbox_id'.freeze
  INCLUDES = %w[equal_to contains].freeze
  EXCLUDES = %w[not_equal_to does_not_contain].freeze
  OPERATORS = (INCLUDES + EXCLUDES).freeze

  module_function

  def membership?(condition)
    condition['attribute_key'] == KEY && condition['custom_attribute_type'].blank? && OPERATORS.include?(condition['filter_operator'])
  end

  # Whether the conversation meets the condition, for the membership operators.
  def matches?(conversation, condition)
    values = Array(condition['values']).filter_map { |value| Integer(value.to_s, exception: false) }
    hit = inbox_ids(conversation).intersect?(values)
    INCLUDES.include?(condition['filter_operator']) ? hit : !hit
  end

  def inbox_ids(conversation)
    return [conversation.inbox_id] unless conversation.group_audience?

    GroupAudience.visible_rows.where(contact_id: conversation.contact_id).pluck(:inbox_id)
  end
end

# The automation condition on the conversation's inbox (#1087). A WhatsApp group's conversation is
# kept in the account's hidden system inbox, which no rule can name, so for it the condition asks
# about the inboxes the conversation is seen through instead: the real ones the group is on in,
# whose number is still in it (GroupAudience.visible_rows), read on every evaluation. The system
# inbox itself never counts, groups switched off included: a group's conversation then has no real
# inbox at all. Any other conversation keeps being asked about its own inbox.
#
# Every operator is answered against that set: equal_to and contains ask whether one of those
# inboxes is in the list, not_equal_to and does_not_contain whether none is, is_present and
# is_not_present whether there is any. A list that is empty or holds something that is not an id
# meets nothing, as the SQL it replaces did. contains and does_not_contain are saved as equal_to and
# not_equal_to (AutomationRule), which is what the editor shows; they are answered here only for a
# row stored before that.
module AutomationRules::InboxCondition
  KEY = 'inbox_id'.freeze
  INCLUDES = %w[equal_to contains].freeze
  EXCLUDES = %w[not_equal_to does_not_contain].freeze
  PRESENCE = %w[is_present is_not_present].freeze
  ALIASES = { 'contains' => 'equal_to', 'does_not_contain' => 'not_equal_to' }.freeze

  module_function

  def handles?(condition)
    condition['attribute_key'] == KEY && condition['custom_attribute_type'].blank? &&
      (INCLUDES + EXCLUDES + PRESENCE).include?(condition['filter_operator'])
  end

  # Whether the conversation meets the condition. memo keeps the inboxes read for the clauses of
  # one evaluation; the next event reads them afresh.
  def matches?(conversation, condition, memo = {})
    ids = (memo[:inbox_ids] ||= inbox_ids(conversation))
    return ids.any? if condition['filter_operator'] == 'is_present'
    return ids.empty? if condition['filter_operator'] == 'is_not_present'

    values = ids_in(condition['values'])
    return false if values.nil?

    hit = ids.intersect?(values)
    INCLUDES.include?(condition['filter_operator']) ? hit : !hit
  end

  # The listed ids, or nil when the list is empty or holds something that is not one.
  def ids_in(values)
    values = Array(values)
    ids = values.filter_map { |value| Integer(value.to_s, 10, exception: false) }
    ids if ids.any? && ids.size == values.size
  end

  def inbox_ids(conversation)
    return [conversation.inbox_id] unless Whatsapp::Groups::SystemInbox.system?(conversation.inbox)
    return [] unless conversation.group_audience?

    GroupAudience.visible_rows.where(contact_id: conversation.contact_id).pluck(:inbox_id)
  end

  # The conditions with each membership alias on the inbox as the operator it is saved as.
  def canonical_all(conditions)
    conditions.is_a?(Array) ? conditions.map { |condition| canonical(condition) } : conditions
  end

  def canonical(condition)
    return condition unless condition.is_a?(Hash) && condition['attribute_key'] == KEY && condition['custom_attribute_type'].blank?
    return condition unless ALIASES.key?(condition['filter_operator'])

    condition.merge('filter_operator' => ALIASES[condition['filter_operator']])
  end
end

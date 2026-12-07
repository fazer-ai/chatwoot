# The automation condition telling a WhatsApp group's conversation from an individual one (#1049),
# with the values of the conversation filter. A rule keeps it valid with groups turned off: every
# conversation then counts as individual (AutomationRules::ConditionsFilterService).
module AutomationRules::GroupTypeCondition
  KEY = 'group_type'.freeze
  ERROR = "Automation condition #{KEY} accepts #{Conversation.group_types.keys.join(', ')}.".freeze

  module_function

  def valid?(conditions)
    Array(conditions).select { |condition| condition['attribute_key'] == KEY }.all? do |condition|
      values = Array(condition['values'])
      values.any? && values.all? { |value| Conversation.group_types.key?(value.to_s) }
    end
  end
end

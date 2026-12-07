# The automation condition telling a WhatsApp group's conversation from an individual one (#1049),
# with the operators and values of the conversation filter: a list of individual or group. A rule
# keeps it valid with groups turned off: every conversation then counts as individual
# (AutomationRules::ConditionsFilterService). A condition on an account attribute that happens to be
# called group_type (it declares `custom_attribute_type`) is that attribute's, and is not checked here.
module AutomationRules::GroupTypeCondition
  KEY = 'group_type'.freeze
  OPERATORS = %w[equal_to not_equal_to].freeze
  EVENTS = %w[conversation_created conversation_updated conversation_opened conversation_resolved message_created].freeze
  ERROR = "Automation condition #{KEY} takes #{OPERATORS.join(' or ')} with a list of #{Conversation.group_types.keys.join(', ')}, " \
          "on #{EVENTS.join(', ')}.".freeze

  module_function

  def valid?(conditions, event_name)
    built_in = Array(conditions).select { |condition| standard?(condition) }
    return true if built_in.empty?
    return false unless EVENTS.include?(event_name)

    built_in.all? { |condition| OPERATORS.include?(condition['filter_operator']) && valid_values?(condition['values']) }
  end

  def valid_values?(values)
    values.is_a?(Array) && values.any? && values.all? { |value| Conversation.group_types.key?(value.to_s) }
  end

  def standard?(condition)
    condition['attribute_key'] == KEY && condition['custom_attribute_type'].blank?
  end
end

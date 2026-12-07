# The automation condition telling a WhatsApp group's conversation from an individual one (#1049),
# with the operators and values of the conversation filter: a list of individual or group. A rule
# keeps it valid with groups turned off: every conversation then counts as individual
# (AutomationRules::ConditionsFilterService). A condition on an account attribute that happens to be
# called group_type (it declares `custom_attribute_type`) is that attribute's, and is not checked here.
module AutomationRules::GroupTypeCondition
  KEY = 'group_type'.freeze
  OPERATORS = %w[equal_to not_equal_to].freeze
  ERROR = "Automation condition #{KEY} takes #{OPERATORS.join(' or ')} with a list of #{Conversation.group_types.keys.join(', ')}.".freeze

  module_function

  def valid?(conditions)
    Array(conditions).select { |condition| standard?(condition) }.all? do |condition|
      values = condition['values']
      OPERATORS.include?(condition['filter_operator']) && values.is_a?(Array) && values.any? &&
        values.all? { |value| Conversation.group_types.key?(value.to_s) }
    end
  end

  def standard?(condition)
    condition['attribute_key'] == KEY && condition['custom_attribute_type'].blank?
  end
end

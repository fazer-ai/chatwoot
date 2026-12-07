# The automation condition telling a WhatsApp group's conversation from an individual one (#1049),
# with the operators and values of the conversation filter: a list of individual or group. A rule
# keeps it valid with groups turned off: every conversation then counts as individual
# (AutomationRules::ConditionsFilterService).
#
# The key is reserved for new account attributes (CustomAttributeDefinition::AUTOMATION_ATTRIBUTES).
# An account whose attribute took it before keeps that attribute's conditions (they declare
# `custom_attribute_type` and must name an attribute the account has), and is not offered the
# built-in one: the two could not be told apart when the rule is edited.
module AutomationRules::GroupTypeCondition
  KEY = 'group_type'.freeze
  OPERATORS = %w[equal_to not_equal_to].freeze
  EVENTS = %w[conversation_created conversation_updated conversation_opened conversation_resolved message_created].freeze
  ERROR = "Automation condition #{KEY} takes #{OPERATORS.join(' or ')} with a list of #{Conversation.group_types.keys.join(', ')}, " \
          "on #{EVENTS.join(', ')}.".freeze

  module_function

  def valid?(conditions, event_name, account)
    named = Array(conditions).select { |condition| condition['attribute_key'] == KEY }
    return true if named.empty?

    custom, built_in = named.partition { |condition| condition['custom_attribute_type'].present? }
    custom.all? { |condition| attribute(account, condition['custom_attribute_type']) } && valid_built_in?(built_in, event_name, account)
  end

  def valid_built_in?(built_in, event_name, account)
    return true if built_in.empty?
    return false unless EVENTS.include?(event_name)
    return false if %w[conversation_attribute contact_attribute].any? { |model| attribute(account, model) }

    built_in.all? { |condition| OPERATORS.include?(condition['filter_operator']) && valid_values?(condition['values']) }
  end

  def valid_values?(values)
    values.is_a?(Array) && values.any? && values.all? { |value| Conversation.group_types.key?(value.to_s) }
  end

  # With groups turned off, every conversation counts as individual: a rule saved with the condition
  # keeps working, and a group's conversation left from before is not told apart.
  def off?(attribute_key) = attribute_key == KEY && !Whatsapp::Session::Registry.groups_enabled?

  # Whether an individual conversation meets the condition.
  def individual_matches?(condition)
    listed = Array(condition['values']).map(&:to_s).include?('individual')
    condition['filter_operator'] == 'not_equal_to' ? !listed : listed
  end

  def attribute(account, model)
    account.custom_attribute_definitions.exists?(attribute_key: KEY, attribute_model: model)
  end
end

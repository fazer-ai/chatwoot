# An inbox condition saved as `contains`/`does_not_contain`, which the API accepts since #1121, is stored
# as the operator the editor shows for it, as RetireWhatsappGroupsSystemInbox wrote the older ones (#1138).
# A rule is also read that way, for one an older web process still writes with the alias while a deploy
# rolls out. A custom attribute that happens to be called inbox_id is not the inbox.
module AutomationRules::InboxOperatorAliases
  ALIASES = { 'contains' => 'equal_to', 'does_not_contain' => 'not_equal_to' }.freeze

  # The same object when nothing is an alias, so a caller that changes the list in place keeps doing so.
  def self.canonical(conditions)
    return conditions unless conditions.is_a?(Array) && conditions.any? { |condition| alias?(condition) }

    conditions.map do |condition|
      next condition unless alias?(condition)

      read = condition.stringify_keys
      read.merge('filter_operator' => ALIASES[read['filter_operator']])
    end
  end

  # Read and stored that way by AutomationRule.
  module Stored
    extend ActiveSupport::Concern

    included { before_validation { self.conditions = conditions } }

    def conditions = AutomationRules::InboxOperatorAliases.canonical(super)

    # Whether the last save changed what the conditions say. A rule an older web process stored with an
    # alias is saved back with the operator it stands for: the same rule, whose armed waits stay (#1142).
    def conditions_changed_in_meaning?
      return false unless saved_change_to_conditions?

      before, after = saved_change_to_conditions
      AutomationRules::InboxOperatorAliases.canonical(before) != AutomationRules::InboxOperatorAliases.canonical(after)
    end
  end

  def self.alias?(condition)
    return false unless condition.is_a?(Hash)

    read = condition.stringify_keys
    read['attribute_key'] == 'inbox_id' && read['custom_attribute_type'].blank? && ALIASES.key?(read['filter_operator'])
  end
end

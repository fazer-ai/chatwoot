# An inbox condition saved as `contains`/`does_not_contain`, which the API accepts since #1121, is stored
# as the operator the editor shows for it, as RetireWhatsappGroupsSystemInbox wrote the older ones (#1138).
# A custom attribute that happens to be called inbox_id is not the inbox.
module AutomationRules::InboxOperatorAliases
  ALIASES = { 'contains' => 'equal_to', 'does_not_contain' => 'not_equal_to' }.freeze

  def self.canonical(conditions)
    return conditions unless conditions.is_a?(Array)

    conditions.map do |condition|
      read = condition.is_a?(Hash) ? condition.stringify_keys : {}
      next condition unless read['attribute_key'] == 'inbox_id' && read['custom_attribute_type'].blank? && ALIASES.key?(read['filter_operator'])

      read.merge('filter_operator' => ALIASES[read['filter_operator']])
    end
  end
end

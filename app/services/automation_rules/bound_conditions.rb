# The automation conditions answered in Ruby and bound into the rule's query as a boolean, like
# Captain's answer, so they take part in the AND/OR chain as any SQL condition does:
# - group_type with groups turned off (#1049, AutomationRules::GroupTypeCondition)
# - the inbox, which for a WhatsApp group's conversation means the real inboxes the group is on in
#   (#1087, AutomationRules::InboxCondition)
module AutomationRules::BoundConditions
  module_function

  def applies?(condition)
    AutomationRules::GroupTypeCondition.off?(condition['attribute_key']) || AutomationRules::InboxCondition.handles?(condition)
  end

  # memo is shared by the clauses of one evaluation (AutomationRules::InboxCondition.matches?).
  def answer(conversation, condition, memo = {})
    return AutomationRules::GroupTypeCondition.individual_matches?(condition) if AutomationRules::GroupTypeCondition.off?(condition['attribute_key'])

    AutomationRules::InboxCondition.matches?(conversation, condition, memo)
  end
end

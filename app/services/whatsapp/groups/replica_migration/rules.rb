# Automation rules whose inbox condition names a system inbox (only the API could write one: no
# screen lists it) stop naming it when the groups move to replicas (#1134), and keep matching what they
# matched: a group's conversation. The system inbox held every group of the account, so
#
# - `inbox is the system inbox` becomes `inbox is one of those that show some group
#   (Whatsapp::Groups::UpgradeRestore::Audience.visible_rows) AND the conversation is a group`, or only `the conversation is a group`
#   when no inbox shows one. The pair is joined by AND, which binds tighter than the OR around it, so
#   the rule's AND/OR chain reads the same.
# - `inbox is not the system inbox` becomes `the conversation is not a group`.
#
# A condition that cannot be said that way (the system inbox listed with other inboxes, another
# operator), or a rule the group condition is not valid on (AutomationRules::GroupTypeCondition), loses
# the system inbox and is switched off for an administrator to review, rather than matching more than
# it did. The rule before and after is kept (BACKUP), for the rollback to undo only what the move did.
class Whatsapp::Groups::ReplicaMigration::Rules
  BACKUP = 'WHATSAPP_GROUP_REPLICAS_RULES_BEFORE'.freeze
  KEY = 'inbox_id'.freeze
  GROUP = AutomationRules::GroupTypeCondition::KEY

  def perform
    system_inboxes.each do |account_id, system_inbox_id|
      AutomationRule.where(account_id: account_id).find_each { |rule| rewrite(rule, system_inbox_id) }
    end
  end

  # Puts back the conditions the migration changed, on the rules that still exist and that nobody edited
  # since. A rule switched on or off since keeps that choice.
  def restore
    backup = InstallationConfig.find_by(name: BACKUP)
    return if backup.nil?

    backup.value.to_h.each do |rule_id, saved|
      rule = AutomationRule.find_by(id: rule_id)
      restore_rule(rule, saved) if rule
    end
    backup.destroy!
  end

  private

  def system_inboxes = Inbox.where(whatsapp_groups_system: true).pluck(:account_id, :id)

  def restore_rule(rule, saved)
    migrated = saved['migrated']
    return if migrated.nil? || rule.conditions != migrated['conditions']

    active = rule.active == migrated['active'] ? saved['active'] : rule.active
    rule.update_columns(conditions: saved['conditions'], active: active, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
  end

  def rewrite(rule, system_inbox_id)
    conditions = Array(rule.conditions).map { |condition| condition.to_h.deep_dup }
    return unless conditions.any? { |condition| names?(condition, system_inbox_id) }

    shown = shown_inbox_ids(rule.account_id)
    @exact = true
    conditions = conditions.flat_map { |condition| replace(condition, system_inbox_id, shown) }
    conditions.last['query_operator'] = nil if conditions.any?
    active = rule.active && still_valid?(rule, conditions)
    remember(rule, conditions, active)
    rule.update_columns(conditions: conditions, active: active, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
  end

  def still_valid?(rule, conditions)
    conditions.any? && @exact && AutomationRules::GroupTypeCondition.valid?(conditions, rule.event_name, rule.account)
  end

  def names?(condition, system_inbox_id)
    condition['attribute_key'] == KEY && Array(condition['values']).any? { |value| value.to_s == system_inbox_id.to_s }
  end

  def replace(condition, system_inbox_id, shown)
    return [condition] unless names?(condition, system_inbox_id)

    others = Array(condition['values']).reject { |value| value.to_s == system_inbox_id.to_s }
    return exactly(condition, shown) if others.empty? && %w[equal_to not_equal_to].include?(condition['filter_operator'])

    @exact = false
    others.empty? ? [] : [condition.merge('values' => others)]
  end

  def exactly(condition, shown)
    return [group_condition('not_equal_to', condition['query_operator'])] if condition['filter_operator'] == 'not_equal_to'

    equal_to(condition, shown)
  end

  def equal_to(condition, shown)
    group = group_condition('equal_to', condition['query_operator'])
    return [group] if shown.empty?

    [condition.merge('values' => shown, 'query_operator' => 'and'), group]
  end

  def group_condition(operator, query_operator)
    { 'attribute_key' => GROUP, 'filter_operator' => operator, 'values' => ['group'], 'query_operator' => query_operator }
  end

  def shown_inbox_ids(account_id)
    Whatsapp::Groups::UpgradeRestore::Audience.visible_rows.joins(:inbox).where(inboxes: { account_id: account_id })
                                              .distinct.order(:inbox_id).pluck(:inbox_id)
  end

  def remember(rule, conditions, active)
    config = InstallationConfig.find_or_initialize_by(name: BACKUP)
    saved = config.value.to_h
    saved[rule.id.to_s] ||= { 'conditions' => rule.conditions, 'active' => rule.active,
                              'migrated' => { 'conditions' => conditions, 'active' => active } }
    config.value = saved
    config.save!
  end
end

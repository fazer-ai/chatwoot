# Automation rules whose inbox condition names a system inbox (only the API could write one: no
# screen lists it) stop naming it when the groups move to replicas (#1134). The system inbox is
# swapped for the account's inboxes that show some group (GroupAudience.visible_rows), where group
# conversations now live, and the condition goes when there is none. A rule left with no condition at
# all is switched off rather than run on every conversation. The conditions before the change are kept
# (BACKUP), for the rollback to put back.
class Whatsapp::Groups::ReplicaMigration::Rules
  BACKUP = 'WHATSAPP_GROUP_REPLICAS_RULES_BEFORE'.freeze
  KEY = 'inbox_id'.freeze

  def perform
    system_inboxes.each do |account_id, system_inbox_id|
      AutomationRule.where(account_id: account_id).find_each { |rule| rewrite(rule, system_inbox_id) }
    end
  end

  # Puts back the conditions the migration changed, on the rules that still exist.
  def restore
    backup = InstallationConfig.find_by(name: BACKUP)
    return if backup.nil?

    backup.value.to_h.each do |rule_id, saved|
      rule = AutomationRule.find_by(id: rule_id)
      rule&.update_columns(conditions: saved['conditions'], active: saved['active'], updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end
    backup.destroy!
  end

  private

  def system_inboxes = Inbox.where(whatsapp_groups_system: true).pluck(:account_id, :id)

  def rewrite(rule, system_inbox_id)
    conditions = Array(rule.conditions).map { |condition| condition.to_h.deep_dup }
    return unless conditions.any? { |condition| names?(condition, system_inbox_id) }

    remember(rule)
    shown = shown_inbox_ids(rule.account_id)
    conditions = conditions.filter_map { |condition| replace(condition, system_inbox_id, shown) }
    conditions.last['query_operator'] = nil if conditions.any?
    rule.update_columns(conditions: conditions, active: rule.active && conditions.any?, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
  end

  def names?(condition, system_inbox_id)
    condition['attribute_key'] == KEY && Array(condition['values']).any? { |value| value.to_s == system_inbox_id.to_s }
  end

  def replace(condition, system_inbox_id, shown)
    return condition unless names?(condition, system_inbox_id)

    values = Array(condition['values']).reject { |value| value.to_s == system_inbox_id.to_s }
    values = (values.map { |value| Integer(value.to_s, 10, exception: false) || value } | shown)
    values.empty? ? nil : condition.merge('values' => values)
  end

  def shown_inbox_ids(account_id)
    GroupAudience.visible_rows.joins(:inbox).where(inboxes: { account_id: account_id }).distinct.order(:inbox_id).pluck(:inbox_id)
  end

  def remember(rule)
    config = InstallationConfig.find_or_initialize_by(name: BACKUP)
    saved = config.value.to_h
    saved[rule.id.to_s] ||= { 'conditions' => rule.conditions, 'active' => rule.active }
    config.value = saved
    config.save!
  end
end

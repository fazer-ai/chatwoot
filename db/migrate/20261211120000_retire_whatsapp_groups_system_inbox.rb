# Checkpoint 4 of WhatsApp group replicas (#1127, #1138): nobody sees the system inbox's conversations
# any more, and nothing reads a group's conversation through the inboxes the group is on in. The data
# stays where it is (the system inbox, its conversations and the record of the move), so the rollback
# of checkpoint 3 (MigrateWhatsappGroupsToReplicas#down) still has it. Two things follow:
#
# - An automation rule's inbox condition stored as `contains` or `does_not_contain`, which the release
#   before this one read as `equal_to` and `not_equal_to` (#1121), is written as that operator. The
#   alias went with the system inbox, and the rules API already returned those operators. Written in
#   SQL, so the rule's `updated_at`, its armed waits and its monitor clock do not move.
# - The cached unread counts of every account that kept groups in the system inbox are dropped, to be
#   built again on the next read: they held each group's conversation under every inbox the group was
#   on in, which nothing takes out now.
#
# `down` writes no condition back: the release before this one reads the canonical operators as it
# read the aliases. It drops the cached counts again, which that release builds its own way.
class RetireWhatsappGroupsSystemInbox < ActiveRecord::Migration[7.2]
  ALIASES = { 'contains' => 'equal_to', 'does_not_contain' => 'not_equal_to' }.freeze

  def up
    canonicalize_inbox_conditions
    clear_unread_counts
  end

  def down
    clear_unread_counts
  end

  private

  def canonicalize_inbox_conditions
    ALIASES.each do |from, to|
      aliased = inbox_condition(from)
      execute(<<~SQL.squish)
        UPDATE automation_rules
        SET conditions = (
          SELECT jsonb_agg(
            CASE WHEN #{aliased} THEN jsonb_set(condition, '{filter_operator}', to_jsonb(#{connection.quote(to)}::text)) ELSE condition END
            ORDER BY ordinality
          )
          FROM jsonb_array_elements(automation_rules.conditions) WITH ORDINALITY AS elements(condition, ordinality)
        )
        WHERE jsonb_typeof(conditions) = 'array'
          AND EXISTS (SELECT 1 FROM jsonb_array_elements(automation_rules.conditions) AS element(condition) WHERE #{aliased})
      SQL
    end
  end

  # An inbox condition (not a custom attribute that happens to be called inbox_id) with this operator.
  def inbox_condition(operator)
    "condition->>'attribute_key' = 'inbox_id' AND COALESCE(condition->>'custom_attribute_type', '') = '' " \
      "AND condition->>'filter_operator' = #{connection.quote(operator)}"
  end

  def clear_unread_counts
    account_ids = select_values('SELECT DISTINCT account_id FROM inboxes WHERE whatsapp_groups_system = TRUE')
    account_ids.each { |account_id| Conversations::UnreadCounts::Store.clear_account!(account_id.to_i) }
  end
end

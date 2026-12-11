# Moves what hangs off a group's old conversations onto the group's one conversation before the old
# ones are deleted (Whatsapp::Groups::HistoryMerge), so deleting them takes nothing with it. Every
# table with a `conversation_id` is read from the database, the Pro edition's included, and
# repointed:
#
# - scheduled and recurring messages also take the system inbox, and name the number they were
#   scheduled through (`sent_via_inbox_id`), so they go out through it. The send itself checks that
#   the number can still send in the group, and fails with the reason when it cannot
#   (ScheduledMessages::SendScheduledMessageJob#fail_send_as), never through another number.
# - reporting, SLA, call and outcome rows keep their own `inbox_id`: they say where it happened.
# - participants who cannot see the group's conversation are left out
#   (ConversationParticipant#ensure_inbox_access).
# - Captain's outcome episodes are all kept, as one chain of the group's conversation: the earliest
#   stays its `initial` episode and every later `initial` becomes a `reopen`, and an episode still
#   open closes where the next one starts, so the one-initial and one-open indexes hold. Two that
#   started at the same moment (one group message, recorded by two inboxes) are set a microsecond
#   apart, so the unique boundary holds too.
# - where the group's conversation already holds the equivalent row (the same agent participating,
#   mentioned or pinning, the same SLA applied, a monitor's or Captain's verdict), that row stands
#   and the old one goes. The events of an SLA applied twice move to the one that stays first.
# - automation runs waiting on an old conversation are dropped, as deleting that conversation
#   always does (Conversation#automation_rule_pending_executions): it no longer exists to act on.
# - notifications about an old conversation point at the group's.
#
# Then every old conversation is checked empty, table by table, and the merge stops (rolled back)
# if anything still points at one: a child nobody decided about is never deleted along with it.
class Whatsapp::Groups::HistoryMerge::Dependents
  Repoint = Whatsapp::Groups::HistoryMerge::Repoint
  class NotEmpty < StandardError; end

  DROP_ON_CONFLICT = %w[
    applied_slas captain_faq_observations conversation_monitor_automation_deliveries conversation_monitor_evaluations
    conversation_monitor_work_items conversation_participants conversation_pins copilot_review_findings mentions
  ].freeze
  DROPPED = %w[automation_rule_pending_executions].freeze

  # `origins` is { old conversation id => the real inbox it was in }.
  def initialize(target:, origins:)
    @target = target
    # A promoted old conversation is the target: its scheduled messages are prepared too.
    @scheduled_origins = origins
    @origins = origins.except(target.id)
  end

  def perform
    prepare_scheduled
    return if @origins.empty?

    leave_out_unseen_participants
    chain_outcomes
    keep_sla_events
    DROPPED.each { |table| Repoint.connection.exec_delete("DELETE FROM #{table} WHERE conversation_id IN (#{ids.join(', ')})") }
    mapping = ids.index_with { @target.id }
    Repoint.tables_with('conversation_id', except: %w[messages]).each do |table|
      Repoint.remap(table, 'conversation_id', mapping, on_conflict: DROP_ON_CONFLICT.include?(table) ? :drop : :raise)
    end
    %w[primary secondary].each do |actor|
      Repoint.remap('notifications', "#{actor}_actor_id", mapping, scope: "t.#{actor}_actor_type = 'Conversation'")
    end
    assert_empty!
  end

  private

  def ids = @origins.keys

  # rubocop:disable Rails/SkipsModelValidations
  def prepare_scheduled
    @scheduled_origins.each do |conversation_id, inbox|
      [ScheduledMessage, RecurringScheduledMessage].each do |model|
        scheduled = model.where(conversation_id: conversation_id)
        # What was scheduled in the system inbox names no number: none is chosen for it here.
        scheduled.where(sent_via_inbox_id: nil).update_all(sent_via_inbox_id: inbox.id) unless Whatsapp::Groups::SystemInbox.system?(inbox)
        scheduled.update_all(inbox_id: @target.inbox_id)
      end
    end
  end
  # rubocop:enable Rails/SkipsModelValidations

  def leave_out_unseen_participants
    seen_by = Whatsapp::Groups::UpgradeRestore::Audience.assignable_agents(@target).map(&:id)
    ConversationParticipant.where(conversation_id: ids).where.not(user_id: seen_by).delete_all
  end

  def chain_outcomes
    return unless Repoint.connection.table_exists?('conversation_outcomes')

    Repoint.connection.exec_update(<<~SQL.squish)
      WITH alike AS (
        SELECT id, ROW_NUMBER() OVER (PARTITION BY started_at ORDER BY id) - 1 AS shift
        FROM conversation_outcomes WHERE conversation_id IN (#{chained_ids})
      )
      UPDATE conversation_outcomes AS o SET started_at = o.started_at + alike.shift * INTERVAL '1 microsecond'
      FROM alike WHERE o.id = alike.id AND alike.shift > 0
    SQL
    Repoint.connection.exec_update(<<~SQL.squish)
      WITH chain AS (
        SELECT id, ROW_NUMBER() OVER (ORDER BY started_at, id) AS position, LEAD(started_at) OVER (ORDER BY started_at, id) AS next_start
        FROM conversation_outcomes WHERE conversation_id IN (#{chained_ids})
      )
      UPDATE conversation_outcomes AS o
      SET episode_trigger = CASE WHEN chain.position > 1 AND o.episode_trigger = 'initial' THEN 'reopen' ELSE o.episode_trigger END,
          ended_at = CASE WHEN o.ended_at IS NULL THEN chain.next_start ELSE o.ended_at END
      FROM chain WHERE o.id = chain.id
    SQL
  end

  def chained_ids = (ids + [@target.id]).map { |id| Integer(id) }.join(', ')

  # The SLA applied to the group's conversation, else the first of the old ones, stands for every
  # application of the same policy, and the others' events move to it before they are dropped.
  def keep_sla_events
    return unless Repoint.connection.table_exists?('applied_slas') && Repoint.connection.table_exists?('sla_events')

    Repoint.connection.exec_update(<<~SQL.squish)
      WITH applied AS (
        SELECT id, FIRST_VALUE(id) OVER (PARTITION BY sla_policy_id ORDER BY conversation_id = #{Integer(@target.id)} DESC, id) AS kept
        FROM applied_slas WHERE conversation_id IN (#{chained_ids})
      )
      UPDATE sla_events AS e SET applied_sla_id = applied.kept FROM applied WHERE e.applied_sla_id = applied.id AND applied.id <> applied.kept
    SQL
  end

  def assert_empty!
    left = Repoint.tables_with('conversation_id').filter_map do |table|
      count = Repoint.count(table, 'conversation_id', ids)
      "#{table}=#{count}" if count.positive?
    end
    %w[primary secondary].each do |actor|
      count = Repoint.count('notifications', "#{actor}_actor_id", ids, scope: "#{actor}_actor_type = 'Conversation'")
      left << "notifications.#{actor}=#{count}" if count.positive?
    end
    raise NotEmpty, "conversations #{ids.join(', ')} still have #{left.join(', ')}" if left.any?
  end
end

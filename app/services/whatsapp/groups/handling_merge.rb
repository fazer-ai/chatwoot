# Carries the handling of a WhatsApp group's old conversations into the group's one conversation
# when their history is moved there (Whatsapp::Groups::HistoryMerge, #1083). The messages, private
# notes included, move on their own, and participants and mentions with the rest of what hangs off a
# conversation (Whatsapp::Groups::HistoryMerge::Dependents). This is what is left:
#
# - labels: the group's conversation ends up with every label any of them had.
# - assignee and team: the group's conversation keeps its own, each one it has. One it lacks comes
#   from the most recently active old conversation that is open, by the same rules as assigning it
#   by hand: an agent who can see the group's conversation (an administrator, or a member of an
#   inbox the group is on in), in the team when it has one, never beside an AI assignee, and never
#   a bot, which the system inbox does not run.
# - status: open when any of them was open.
# - custom attributes: all of them merged, the group's conversation winning a conflict, then the
#   most recently active old conversation.
# - Kanban task (Pro edition, `conversations.kanban_task_id`, read only where the column exists): the
#   group's conversation keeps its own, else takes the most recently active old one's. A
#   conversation is on one task at most, so any other task an old conversation was on loses the
#   link (the task itself stays), and is logged by id.
# - clocks, each by its own rule: the latest activity, the latest message, the first reply ever,
#   the earliest time it has been waiting since its last reply (a reply as Message counts one when
#   it is written, #human_response? or #bot_response?), and the latest time an agent, the assignee
#   and the contact saw it when the group's conversation has none of its own.
#
# Written past the model callbacks, as consolidation rather than an agent's action: no automation,
# webhook, notification or activity line fires for it. Who sees what is pushed afterwards by
# Whatsapp::Groups::AudienceChange, which reloads the conversation for open dashboards and
# recalculates the unread counts.
class Whatsapp::Groups::HandlingMerge
  LABELS = 'labels'.freeze
  OPEN = 'open'.freeze
  KANBAN_TASK = 'kanban_task_id'.freeze
  NOT_REACTION = "((content_attributes#>>'{}')::jsonb->>'is_reaction' = 'true') IS NOT TRUE".freeze
  # Message#human_response? or Message#bot_response?, in SQL.
  REPLY = <<~SQL.squish.freeze
    message_type = 1 AND (sender_type IN (#{Message::BOT_SENDER_TYPES.map { |type| "'#{type}'" }.join(', ')}) OR (#{NOT_REACTION}
      AND COALESCE((content_attributes#>>'{}')::jsonb->>'forwarded_message_id', '') = ''
      AND COALESCE((content_attributes#>>'{}')::jsonb->>'automation_rule_id', '') = ''
      AND COALESCE(additional_attributes->>'campaign_id', '') = ''
      AND (sender_type = 'User' OR COALESCE((content_attributes#>>'{}')::jsonb->>'external_echo', '') NOT IN ('', 'false'))))
  SQL

  # `others` are the old conversations about to be deleted, and `target` is the group's conversation.
  def initialize(target:, others:)
    @target = target
    @others = others.sort_by { |conversation| [conversation.last_activity_at, conversation.id] }
  end

  def perform
    return if @others.empty?

    merge_labels
    attributes = handling_attributes.merge(clocks)
    attributes[:waiting_since] = waiting_since(attributes.fetch(:status, @target.status))
    @target.update_columns(attributes) # rubocop:disable Rails/SkipsModelValidations
    merge_kanban_task
  end

  private

  def handling_attributes
    open_source = @others.reverse.find { |conversation| conversation.status == OPEN }
    attributes = { custom_attributes: merged_custom_attributes }
    return attributes if open_source.nil?

    attributes.merge!(status: OPEN, snoozed_until: nil) unless @target.status == OPEN # rubocop:disable Performance/RedundantMerge
    attributes.merge(handler(open_source))
  end

  # Each of team and assignee the group's conversation lacks, from the old open conversation.
  def handler(open_source)
    handler = {}
    handler[:team_id] = open_source.team_id if @target.team_id.nil? && open_source.team_id
    handler[:assignee_id] = open_source.assignee_id if inherits_assignee?(open_source, handler[:team_id] || @target.team_id)
    handler
  end

  def inherits_assignee?(open_source, team_id)
    return false if open_source.assignee_id.nil? || @target.assignee_id || @target.assignee_agent_bot_id
    return false if Whatsapp::Groups::UpgradeRestore::Audience.assignable_agents(@target).none? { |user| user.id == open_source.assignee_id }

    team_id.nil? || TeamMember.exists?(team_id: team_id, user_id: open_source.assignee_id)
  end

  def merged_custom_attributes
    @others.map { |conversation| conversation.custom_attributes.to_h }.reduce({}, :merge).merge(@target.custom_attributes.to_h)
  end

  def clocks
    all = @others + [@target]
    {
      last_activity_at: latest(all, :last_activity_at), last_message_at: latest(all, :last_message_at),
      first_reply_created_at: all.filter_map(&:first_reply_created_at).min, contact_last_seen_at: latest(all, :contact_last_seen_at),
      agent_last_seen_at: @target.agent_last_seen_at || latest(@others, :agent_last_seen_at),
      assignee_last_seen_at: @target.assignee_last_seen_at || latest(@others, :assignee_last_seen_at)
    }
  end

  def latest(conversations, clock) = conversations.filter_map(&clock).max

  # As Message keeps it: set by the first incoming message after the last reply, cleared by a
  # reply, and empty once resolved. Reactions do not count either way.
  # By time, then id: a message written in the same second after the reply still waits.
  def waiting_since(status)
    return nil if status.to_s == 'resolved'

    messages = Message.where(conversation_id: @target.id, private: false).reorder(nil)
    replied_at, reply_id = messages.where(REPLY).reorder(created_at: :desc, id: :desc).pick(:created_at, :id)
    waiting = messages.where(message_type: :incoming).where(NOT_REACTION)
    waiting = waiting.where('(created_at, id) > (?, ?)', replied_at, reply_id) if replied_at
    waiting.minimum(:created_at)
  end

  # Through SQL: the column is the Pro edition's, which this model does not declare.
  def merge_kanban_task
    return unless Conversation.connection.column_exists?(:conversations, KANBAN_TASK)

    tasks = kanban_tasks
    linked = tasks.values.compact
    return if linked.empty?

    lost = linked.uniq - [linked.first]
    if lost.any?
      Rails.logger.warn("[Whatsapp::Groups::HandlingMerge] conversation ##{@target.id} keeps Kanban task ##{linked.first}, " \
                        "tasks #{lost.join(', ')} lose the link")
    end
    Conversation.connection.exec_update("UPDATE conversations SET #{KANBAN_TASK} = #{Integer(linked.first)} WHERE id = #{Integer(@target.id)}")
  end

  # { conversation id => task id }, the group's conversation first, then the most recently active.
  def kanban_tasks
    ids = [@target.id] + @others.reverse.map(&:id)
    rows = Conversation.connection.select_rows("SELECT id, #{KANBAN_TASK} FROM conversations WHERE id IN (#{ids.join(', ')})")
                       .to_h { |id, task| [id.to_i, task&.to_i] }
    ids.index_with { |id| rows[id] }
  end

  # The cached list is what lists, filters and counts read, so it is written with the taggings.
  def merge_labels
    names = @target.label_list.to_a
    @others.each { |conversation| names |= conversation.label_list.to_a }
    (names - @target.label_list.to_a).each do |name|
      tag = ActsAsTaggableOn::Tag.find_or_create_with_like_by_name(name)
      ActsAsTaggableOn::Tagging.find_or_create_by!(tag: tag, taggable: @target, context: LABELS)
    end
    @target.update_columns(cached_label_list: names.join(', ')) # rubocop:disable Rails/SkipsModelValidations
  end
end

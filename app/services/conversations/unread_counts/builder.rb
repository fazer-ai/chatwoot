class Conversations::UnreadCounts::Builder
  BATCH_SIZE = 1000
  COLUMNS = %i[id inbox_id assignee_id cached_label_list team_id contact_id group_type].freeze

  attr_reader :account

  def initialize(account)
    @account = account
  end

  def build_base!
    store.clear_account!(account.id)
    write_memberships(assignment: false)
    store.mark_base_ready!(account.id)
  end

  def build_assignment!
    store.clear_assignment!(account.id)
    write_memberships(assignment: true)
    store.mark_assignment_ready!(account.id)
  end

  def build_all!
    build_base!
    build_assignment!
  end

  private

  def write_memberships(assignment:)
    unread_conversations.in_batches(of: BATCH_SIZE) do |relation|
      relation = relation.where(assignee_agent_bot_id: nil) if assignment
      rows = relation.pluck(*COLUMNS).map { |row| COLUMNS.zip(row).to_h }
      group_inboxes = group_inboxes_for(rows)
      memberships = rows.flat_map { |row| memberships_for(row, group_inboxes) }

      store.add_memberships(account_id: account.id, memberships: memberships, assignment: assignment)
    end
  end

  def unread_conversations
    account.conversations
           .open
           .joins(:messages)
           .merge(Message.incoming.reorder(nil))
           .where(messages: { account_id: account.id })
           .where(unread_since_last_seen_condition)
           .distinct
  end

  def unread_since_last_seen_condition
    conversations = Conversation.arel_table
    messages = Message.arel_table

    conversations[:agent_last_seen_at].eq(nil).or(messages[:created_at].gt(conversations[:agent_last_seen_at]))
  end

  # A WhatsApp group's conversation counts under every inbox the group is on in (GroupAudience).
  def memberships_for(row, group_inboxes)
    audience = [row[:inbox_id]] | group_inboxes.fetch(row[:contact_id], [])
    audience.map do |inbox_id|
      { conversation_id: row[:id], inbox_id: inbox_id, assignee_id: row[:assignee_id], team_id: row[:team_id],
        label_ids: label_ids_for(row[:cached_label_list]) }
    end
  end

  # The real inboxes each WhatsApp group of the batch is seen through (GroupAudience.visible_rows).
  def group_inboxes_for(rows)
    return {} unless GroupAudience.groups_enabled?

    contact_ids = rows.select { |row| row[:group_type] == 'group' }.pluck(:contact_id)
    return {} if contact_ids.empty?

    GroupAudience.visible_rows.where(contact_id: contact_ids).pluck(:contact_id, :inbox_id)
                 .group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
  end

  def label_ids_for(cached_label_list)
    label_titles = cached_label_list.to_s.split(',').map(&:strip).compact_blank
    labels_by_title.values_at(*label_titles).compact
  end

  def labels_by_title
    @labels_by_title ||= account.labels.pluck(:title, :id).to_h
  end

  def store
    ::Conversations::UnreadCounts::Store
  end
end

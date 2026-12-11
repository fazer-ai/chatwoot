# The consolidated view of a WhatsApp group's replicas (#1127, checkpoint 2, #1131), behind the same
# account switch as the replicas themselves (Whatsapp::Groups::Replicas).
#
# A person who sees two or more of a group's replicas sees the group once: one entry in a conversation
# list that is not filtered by inbox, one timeline, and a panel with each replica's state. The
# replicas stay what they are, plain conversations of their inboxes, and every action still acts on
# one of them. With an inbox filter the list shows that inbox's replica as a plain conversation.
#
# The list keeps, of the replicas that match its filters, the one with the latest activity, which is
# the entry's place in the list, and carries the state of the others (`group_entry`): the entry's
# status is the most active among them, its unread count the group messages not seen in any of them,
# each counted once (every replica has its own row for the same message, keyed by its
# GroupMessageContent).
module Whatsapp::Groups::Consolidation
  MARKER_SQL = "(conversations.additional_attributes ->> '#{ConversationGroupReplica::MARKER}') = 'true'".freeze
  # One key per list entry: the group's contact for a replica, the conversation itself otherwise.
  # Negative for a group, so the two ranges never meet.
  KEY_SQL = "CASE WHEN #{MARKER_SQL} THEN -conversations.contact_id ELSE conversations.id END".freeze
  # The unread rows of a replica, as many as the conversation's own count reads.
  UNREAD_LIMIT = Conversation::UNREAD_INCOMING_MESSAGES_LIMIT

  module_function

  # Whether this list is consolidated: the account files groups in replicas and the list is not
  # filtered by inbox.
  def list?(account, params)
    Whatsapp::Groups::Replicas.enabled?(account) && params[:inbox_id].blank?
  end

  # The list with each group's replicas reduced to the one with the latest activity among those the
  # relation keeps.
  def representatives(relation)
    latest = bare(relation).where(MARKER_SQL)
                           .reorder(Arel.sql('conversations.contact_id, conversations.last_activity_at DESC, conversations.id DESC'))
                           .select(Arel.sql('DISTINCT ON (conversations.contact_id) conversations.id'))
    relation.where(Arel.sql("(#{MARKER_SQL}) IS NOT TRUE OR conversations.id IN (#{latest.to_sql})"))
  end

  # Gives every group entry of a loaded page the state of the replicas the relation keeps for it.
  def attach_entries(page, relation)
    groups = page.select { |conversation| group_replica?(conversation) }
    return page if groups.empty?

    states = replica_states(bare(relation).where(MARKER_SQL).where(contact_id: groups.map(&:contact_id)))
    groups.each { |conversation| conversation.group_entry = states[conversation.contact_id] || [] }
    page
  end

  # The state of each replica in the relation, by group contact, its unread rows loaded in one query.
  def replica_states(relation)
    rows = relation.reorder(nil).pluck(:id, :display_id, :contact_id, :inbox_id, :status, :assignee_id, :last_activity_at)
    unread = unread_keys_by_conversation(rows.map(&:first))
    rows.group_by { |row| row[2] }.transform_values do |replicas|
      replicas.map do |row|
        id, display_id, _contact_id, inbox_id, status, assignee_id, last_activity_at = row
        { id: display_id, inbox_id: inbox_id, status: status, assignee_id: assignee_id,
          last_activity_at: last_activity_at.to_i, unread_keys: unread[id] || [] }
      end
    end
  end

  # The unread rows of one replica, keyed as #unread_keys_by_conversation does.
  def unread_keys(conversation)
    unread_keys_by_conversation([conversation.id])[conversation.id] || []
  end

  # The incoming rows each conversation's agents have not seen, newest first and as many as its own
  # unread count reads, each named by the group message it carries (`g<id>`) or, for a row with no
  # shared content, by itself (`m<id>`).
  def unread_keys_by_conversation(conversation_ids)
    return {} if conversation_ids.empty?

    sql = <<~SQL.squish
      SELECT conversations.id, unread.key FROM conversations
      CROSS JOIN LATERAL (
        SELECT CASE WHEN messages.group_message_content_id IS NULL THEN 'm' || messages.id
                    ELSE 'g' || messages.group_message_content_id END AS key
        FROM messages
        WHERE messages.conversation_id = conversations.id AND messages.account_id = conversations.account_id
          AND messages.message_type = #{Message.message_types[:incoming]}
          AND messages.created_at > COALESCE(conversations.agent_last_seen_at, '-infinity')
        ORDER BY messages.created_at DESC LIMIT #{UNREAD_LIMIT}
      ) unread
      WHERE conversations.id IN (#{conversation_ids.map { |id| Integer(id) }.join(',')})
    SQL
    Conversation.connection.select_rows(sql).each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |(id, key), keys|
      keys[id] << key
    end
  end

  # The row `conversation` keeps for the group message that another replica's row `message_id`
  # carries. A quote or a reaction picked in the consolidated view names the row shown, which can be
  # a sibling's, and goes out through `conversation`, so it has to point at that replica's own row of
  # the same message: by the group message both rows share, else, for a row not linked to it yet (a
  # reply sent from the dashboard links only when the provider confirms it), by the WhatsApp id within
  # the same group. Nil for anything else, a private note included: it stays in its replica.
  def own_row(conversation, message_id)
    return if message_id.blank? || !group_replica?(conversation)

    shown = Message.where(account_id: conversation.account_id, private: false).find_by(id: message_id)
    return if shown.nil?

    by_content = conversation.messages.find_by(group_message_content_id: shown[:group_message_content_id]) if shown[:group_message_content_id]
    by_content || same_group_row_by_source(conversation, shown)
  end

  # Only when the WhatsApp id names one row on each side: the cards of a multi-contact share all carry
  # the share's id, so a match among them could quote another person's card.
  def same_group_row_by_source(conversation, shown)
    return if shown.source_id.blank? || shown.conversation.contact_id != conversation.contact_id
    return if shown.conversation.messages.where(source_id: shown.source_id).count > 1

    rows = conversation.messages.where(private: false, source_id: shown.source_id).where.not(id: shown.id).limit(2).to_a
    rows.first if rows.one?
  end

  def group_replica?(conversation)
    conversation.additional_attributes.to_h[ConversationGroupReplica::MARKER] == true
  end

  # The replicas the person may open in the consolidated view of `conversation`: itself and its
  # siblings (Whatsapp::Groups::Replicas.siblings), the oldest inbox first. None while the account
  # switch is off: a replica still awaiting ReplicasOffJob is shown plain, like the list shows it.
  def visible_replicas(conversation, user_context)
    return [] unless Whatsapp::Groups::Replicas.enabled?(conversation.account)
    return [] unless Whatsapp::Groups::Replicas.conversation?(conversation)

    ([conversation] + Whatsapp::Groups::Replicas.siblings(conversation, user_context)).sort_by(&:inbox_id)
  end

  def bare(relation)
    relation.except(:includes, :preload, :eager_load, :order, :limit, :offset, :select)
  end
end

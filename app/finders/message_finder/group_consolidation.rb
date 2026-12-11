# Prepended to MessageFinder: the consolidated timeline of a WhatsApp group (Whatsapp::Groups::
# Consolidation, #1131), asked for with `consolidated`. It reads the rows of every replica the person
# sees and shows each group message once, whatever the number of replicas holding it, plus every
# replica's private notes and activity lines.
#
# Of a group message's rows it keeps, in this order: the row written by the account (the outgoing
# reply, not the echoes the other numbers received), the row of the conversation the view was opened
# from, the oldest. The cursor stays a message id, which may be any replica's.
#
# A page reads at most PER_REPLICA rows of each replica, newest first, which is enough: within a
# replica each group message is one row, so the page's newest messages are among each replica's
# newest rows. Reading every replica's whole history to rank its rows cost seconds on a group in 44
# inboxes.
module MessageFinder::GroupConsolidation
  PER_REPLICA = MessageFinder::PAGE_LIMIT * 2
  def initialize(conversation, params, user_context: nil)
    super(conversation, params)
    @user_context = user_context
  end

  private

  def conversation_messages
    ids = consolidated_conversation_ids
    return super if ids.nil?

    Message.where(conversation_id: ids).where(single_row_per_group_message(ids))
           .includes(:attachments, :sent_via_inbox, :sender, :inbox, sender: { avatar_attachment: [:blob] },
                                                                     group_message_content: { attachments_message: :attachments })
  end

  def messages_latest
    ids = consolidated_conversation_ids
    ids.nil? ? super : consolidated_window(ids, nil)
  end

  def messages_before(before_id)
    ids = consolidated_conversation_ids
    return super if ids.nil? || oversized_message_id?(before_id)

    cursor_id = normalized_message_id(before_id)
    at = cursor_timestamp(cursor_id)
    cursor = at ? ['(messages.created_at, messages.id) < (?, ?)', at, cursor_id] : ['messages.id < ?', cursor_id]
    consolidated_window(ids, Message.sanitize_sql_array(cursor))
  end

  # MessageFinder#page_window over the replicas: the page's rows, and the reactions to them, which sit
  # in the conversation of the row they react to.
  def consolidated_window(ids, cursor_sql)
    window = Message.where("messages.id IN (#{newest_rows_sql(ids, cursor_sql)})").where(single_row_per_group_message(ids))
                    .reorder('messages.created_at desc, messages.id desc').limit(MessageFinder::PAGE_LIMIT)
                    .pluck(:id, :conversation_id, :created_at, :group_message_content_id, :source_id)
    return Message.none if window.empty?

    base = conversation_messages.unscope(:where)
    base.where(id: window.map(&:first)).or(window_reactions(base, ids, window)).reorder('messages.created_at asc, messages.id asc')
  end

  # The reactions to the page's rows and to the other replicas' own rows of the same group messages:
  # a number reacting through "Send as" reacts to its replica's row (ReactionsController through
  # Whatsapp::Groups::Consolidation.own_row). The rows are found by the indexed group message and
  # WhatsApp id, and their reactions only in the conversations holding them and from the oldest row
  # on, since a reaction comes after what it reacts to.
  def window_reactions(base, replica_ids, window)
    rows = window.map { |id, conversation_id, created_at| [id, conversation_id, created_at] } + sibling_rows(replica_ids, window)
    json_path = "(messages.content_attributes#>>'{}')::jsonb"
    base.where(conversation_id: rows.pluck(1).uniq)
        .where('messages.created_at >= ?', rows.map(&:last).min)
        .where("(#{json_path}->>'is_reaction') = 'true' AND (#{json_path}->>'in_reply_to')::bigint IN (:ids)", ids: rows.map(&:first))
  end

  def sibling_rows(replica_ids, window)
    content_ids = window.filter_map { |row| row[3] }
    source_ids = window.filter_map { |row| row[4] if row[3].nil? }
    return [] if content_ids.empty? && source_ids.empty?

    replica_rows = Message.where(conversation_id: replica_ids, private: false).where.not(id: window.map(&:first))
    replica_rows.where(group_message_content_id: content_ids).or(replica_rows.where(source_id: source_ids))
                .pluck(:id, :conversation_id, :created_at)
  end

  def newest_rows_sql(ids, cursor_sql)
    internal = @params[:filter_internal_messages].present? ? 'AND messages.private = FALSE AND messages.message_type <> 2' : ''
    <<~SQL.squish
      SELECT picked.id FROM unnest(ARRAY[#{ids.map { |id| Integer(id) }.join(',')}]::bigint[]) AS replica(id)
      CROSS JOIN LATERAL (
        SELECT messages.id FROM messages
        WHERE messages.conversation_id = replica.id AND messages.account_id = #{Integer(@conversation.account_id)}
          AND #{cursor_sql || 'TRUE'} AND #{MessageFinder::NON_REACTION_CLAUSE.gsub('content_attributes', 'messages.content_attributes')} #{internal}
        ORDER BY messages.created_at DESC, messages.id DESC LIMIT #{PER_REPLICA}
      ) picked
    SQL
  end

  def cursor_timestamp(message_id)
    ids = consolidated_conversation_ids
    return super if ids.nil?

    Message.where(conversation_id: ids, id: message_id).pick(:created_at)
  end

  # The replicas of the consolidated view, or nil for a plain timeline.
  def consolidated_conversation_ids
    return @consolidated_conversation_ids if defined?(@consolidated_conversation_ids)

    @consolidated_conversation_ids =
      if ActiveModel::Type::Boolean.new.cast(@params[:consolidated]) && @user_context
        replicas = Whatsapp::Groups::Consolidation.visible_replicas(@conversation, @user_context)
        replicas.size > 1 ? replicas.map(&:id) : nil
      end
  end

  def single_row_per_group_message(ids)
    list = ids.map { |id| Integer(id) }.join(',')
    <<~SQL.squish
      messages.group_message_content_id IS NULL OR NOT EXISTS (
        SELECT 1 FROM messages other
        WHERE other.group_message_content_id = messages.group_message_content_id
          AND other.conversation_id IN (#{list}) AND other.id <> messages.id
          AND (#{row_rank('other')}, other.id) < (#{row_rank('messages')}, messages.id)
      )
    SQL
  end

  # 0 for the row the account wrote in the conversation opened, up to 3 for an echo in another one.
  def row_rank(table)
    echo = "(((#{table}.content_attributes#>>'{}')::jsonb ->> '#{Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR}') IS NOT NULL)"
    "((CASE WHEN #{echo} THEN 2 ELSE 0 END) + (CASE WHEN #{table}.conversation_id = #{Integer(@conversation.id)} THEN 0 ELSE 1 END))"
  end
end

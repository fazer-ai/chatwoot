# Prepended to MessageFinder: the consolidated timeline of a WhatsApp group (Whatsapp::Groups::
# Consolidation, #1131), asked for with `consolidated`. It reads the rows of every replica the person
# sees and shows each group message once, whatever the number of replicas holding it, plus every
# replica's private notes and activity lines.
#
# Of a group message's rows it keeps, in this order: the row written by the account (the outgoing
# reply, not the echoes the other numbers received), the row of the conversation the view was opened
# from, the oldest. The cursor stays a message id, which may be any replica's.
module MessageFinder::GroupConsolidation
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

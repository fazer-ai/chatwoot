# What Whatsapp::Groups::Admission does for a group filed in replicas (Whatsapp::Groups::Replicas,
# #1128): each inbox files what its own number delivers in its own replica, under its own lock.
module Whatsapp::Groups::ReplicaFiling
  # A replica files what this inbox delivers while the group is on here and its number is in it.
  def own_row_filed?
    row = group_contact_inbox
    row.persisted? && row.group_enabled? && !row.group_left? && !group_contact.blocked? && self.class.handles_groups?(inbox)
  end

  # A replica is serialized per inbox: every path that files into it (live deliveries, history
  # imports, roster events) takes the inbox's own lock on the replica. Its own key, apart from the chat
  # lock the session layer already holds around a live delivery of the same chat.
  def with_replica_lock(sent_at:, ttl:)
    Whatsapp::Session::Inbound::Locks.with_chat_lock(inbox, "replica:#{group_contact_inbox.source_id}", wait: Whatsapp::Groups::Admission::LOCK_WAIT,
                                                                                                        ttl: ttl) do
      refresh!
      next unless filed? && admits_history_at?(sent_at)

      yield
    end
  end

  # Whether another replica already holds this message's file (GroupMessageContent), so this one
  # downloads nothing and reads it from there.
  def shared_file?(source_id)
    return false if !replica? || source_id.blank?

    GroupMessageContent.where(group_contact_id: group_contact.id, source_id: source_id).where.not(attachments_message_id: nil).exists?
  end

  # This inbox's replica's messages.
  def replica_messages
    return Message.none unless group_contact_inbox.persisted?

    Message.where(account_id: group_contact.account_id, conversation_id: Conversation.where(contact_inbox_id: group_contact_inbox.id).select(:id))
  end

  # A reply sent from this inbox's replica, whose echo this inbox's own phone delivers.
  def replica_reserved(ids)
    replica_messages.where(message_type: :outgoing)
                    .where("(content_attributes#>>'{}')::jsonb->>'pending_source_id' IN (?)", ids).order(:id).first
  end

  # This inbox's replica, under the same rules as any conversation of the inbox.
  def replica_conversation(archived: false, occurred_at: nil)
    ContactInbox.transaction do
      group_contact_inbox.lock!
      Whatsapp::Session::Inbound::ConversationFinder.new(
        inbox: inbox, contact: group_contact, contact_inbox: group_contact_inbox, archived: archived, occurred_at: occurred_at
      ).perform
    end
  end

  # Where another of the account's numbers' message lands in this replica: its latest conversation as
  # it is, since such a message reopens nothing (Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR), else a
  # new one.
  def echo_conversation(occurred_at: nil)
    Conversation.where(contact_inbox_id: group_contact_inbox.id).order(:id).last || replica_conversation(occurred_at: occurred_at)
  end

  # How a message the account's number `author` wrote is filed in this replica: outgoing when it is
  # this inbox's own number, incoming and stamped with the author otherwise. Nil for a participant
  # from outside the account.
  def replica_author_stamp(author)
    return if author.nil? || author.id == inbox.id

    { Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR => author.id }
  end
end

# Makes an inbox the owner of a WhatsApp group it is in: the group's conversation lives
# there from now on, and every member inbox files what it delivers into it
# (Whatsapp::Groups::Admission).
#
# The previous owner's conversations move with it, history and all, so the thread an agent
# was reading is the one that keeps going. A group nobody owned yet is synced once, since a
# hidden group was never given its roster.
class Whatsapp::Groups::OwnerChange
  class NotAGroup < StandardError; end
  # The inbox's number is no longer in the group, so it could not reply there.
  class NotAMember < StandardError; end

  attr_reader :contact_inbox

  # `contact_inbox` is the group contact's row in the inbox that becomes the owner.
  def initialize(contact_inbox:)
    @contact_inbox = contact_inbox
  end

  def perform
    raise NotAGroup, "contact ##{group_contact.id} is not a group" unless group_contact.group_type_group?
    # A session inbox converted to Cloud keeps its rows, and could neither receive the group
    # nor reply there: refused like a non-member.
    raise NotAMember, "inbox ##{inbox.id} does not handle groups" unless Whatsapp::Groups::Admission.handles_groups?(inbox)

    outcome = Whatsapp::Groups::Admission.under_current_owner(group_contact) { |previous| change_owner(previous) }
    return contact_inbox if outcome.nil?

    previous, moved = outcome
    sync_roster if previous.nil?
    refresh_unread_counts(moved)
    announce(moved)
    contact_inbox
  end

  private

  def group_contact = contact_inbox.contact
  def inbox = contact_inbox.inbox

  # Called with the owner's chat lock held, which its own deliveries and every relay into it
  # hold while they file (Admission#with_lock), so none of them writes into the old inbox
  # after its threads have moved. Membership is checked here too, under the lock.
  def change_owner(previous)
    group_contact.with_lock do
      # The destination's row is locked with the role change, so a leave reported for it
      # either lands before this check or after the promotion, never in between.
      contact_inbox.lock!
      raise NotAMember, "inbox ##{inbox.id} has left the group" if contact_inbox.group_left?
      next if contact_inbox.group_owner?

      Whatsapp::Groups::Admission.ensure_owner!(group_contact, previous)
      previous&.update!(group_role: :hidden)
      contact_inbox.update!(group_role: :owner, group_filed_since: filed_since(previous))
      moved = previous ? move_conversations(previous) : []
      reindex(moved)
      [previous, moved]
    end
  end

  # A group nothing was filed for until now, because nobody owned it or its owner had left,
  # starts filing at this instant: what it sent meanwhile is not kept
  # (Admission#admits_history_at?). A move between two filing owners keeps the boundary.
  def filed_since(previous)
    return Time.current if previous.nil? || previous.group_left?
    # An owner whose provider stopped handling groups filed nothing since.
    return Time.current unless Whatsapp::Groups::Admission.handles_groups?(previous.inbox)

    previous.group_filed_since
  end

  def move_conversations(previous)
    previous.conversations.to_a.each do |conversation|
      conversation.update!(inbox_id: inbox.id, contact_inbox_id: contact_inbox.id, assignee_id: kept_assignee(conversation),
                           **kept_bot(conversation))
      moved_changes[conversation.id] = conversation.previous_changes.slice('inbox_id', 'assignee_id')
      keep_sending_number(conversation, previous)
      keep_pending_media_source(conversation, previous)
      move_records(conversation)
    end
  end

  # What the old number already sent stays its message: WhatsApp takes an edit or a revoke
  # only from the number that sent it (Whatsapp::Groups::SendingInbox). A send dispatched
  # from now on records the number that dispatches it, so a reply still queued goes out,
  # and is later edited, through the new owner.
  def keep_sending_number(conversation, previous)
    conversation.messages.outgoing.where(sent_via_inbox_id: nil).where.not(source_id: nil)
                .update_all(sent_via_inbox_id: previous.inbox_id) # rubocop:disable Rails/SkipsModelValidations
  end

  # A file still waiting for its bytes is fetched through the session whose reference it is.
  # One written before descriptors carried their inbox would resolve to the new owner after
  # the move, so the old inbox is written on it first. One statement that adds the key to the
  # row as it is when it runs, so an edit or a delete landing meanwhile is not written over,
  # and only for files still waiting: a downloaded one keeps its descriptor but has its
  # attachment. Written back the way `store` keeps the column, as an encoded JSON string.
  def keep_pending_media_source(conversation, previous)
    document = stored_document
    waiting = conversation.messages.where.missing(:attachments)
                          .where(json_value(document, 'pending_media').not_eq(nil))
                          .where(json_value(document, 'pending_media_inbox').eq(nil))
                          .where(json_value(document, Whatsapp::Groups::Admission::DELIVERED_BY).eq(nil))
    source = Arel::Nodes::NamedFunction.new('jsonb_build_object', [quoted('pending_media_inbox'), quoted(previous.inbox_id)])
    merged = Arel::Nodes::InfixOperation.new('||', document, source)
    waiting.update_all( # rubocop:disable Rails/SkipsModelValidations
      content_attributes: Arel::Nodes::NamedFunction.new('to_json', [Arel::Nodes::NamedFunction.new('CAST', [merged.as('text')])])
    )
  end

  # The column as `store` keeps it, an encoded JSON string, read as a document.
  def stored_document
    unwrapped = Arel::Nodes::InfixOperation.new('#>>', Message.arel_table[:content_attributes], quoted('{}'))
    Arel::Nodes::NamedFunction.new('CAST', [unwrapped.as('jsonb')])
  end

  def json_value(document, key) = Arel::Nodes::InfixOperation.new('->>', document, quoted(key))
  def quoted(value) = Arel::Nodes.build_quoted(value)

  # Its messages, and the follow-ups that go out with the thread and would otherwise be
  # destroyed with the old inbox.
  def move_records(conversation)
    [conversation.messages, ScheduledMessage.where(conversation_id: conversation.id),
     RecurringScheduledMessage.where(conversation_id: conversation.id)].each do |records|
      records.update_all(inbox_id: inbox.id) # rubocop:disable Rails/SkipsModelValidations
    end
  end

  def moved_changes = (@moved_changes ||= {})

  # The cached unread counts are kept per inbox, and the event announcing the move does not
  # say which inbox the thread left: told here, with both.
  def refresh_unread_counts(moved)
    moved.each do |conversation|
      Conversations::UnreadCounts::Notifier.new(conversation, changed_attributes: moved_changes[conversation.id]).perform
    end
  end

  # Search authorizes a hit by the inbox it was indexed under, and the move above changed
  # that without a callback. Queued inside the move's transaction, so a move that commits has
  # its reindex on the queue, and one the queue refused rolls back and can be retried whole
  # (Whatsapp::Groups::ReindexJob waits for the commit it was queued from).
  def reindex(moved)
    return if moved.empty? || !ChatwootApp.advanced_search_allowed?

    Whatsapp::Groups::ReindexJob.perform_later(moved.map(&:id), inbox.id)
  end

  # The new inbox's agents get the thread. The old inbox's agents lose access to it, and the
  # dashboard has no event that takes a conversation off a list, so theirs drops it on the
  # next reload, as it does when an agent is removed from an inbox.
  def announce(moved)
    moved.each(&:dispatch_conversation_updated_event)
  end

  # A bot assigned in the old inbox keeps the thread only if it serves the new one too, or
  # every later message would still go to a bot this inbox does not use.
  def kept_bot(conversation)
    return {} if conversation.assignee_agent_bot_id.nil?
    return {} if conversation.ai_assignee_type == 'AgentBot' && serving_bot&.id == conversation.assignee_agent_bot_id

    { assignee_agent_bot_id: nil, ai_assignee_type: nil }
  end

  # A bot configured in the new inbox but switched off there does not serve it.
  def serving_bot
    inbox.agent_bot if inbox.agent_bot_inbox&.active?
  end

  # Whoever was assigned keeps the thread only if they can see it in its new inbox.
  def kept_assignee(conversation)
    assignee_id = conversation.assignee_id
    return if assignee_id.nil?

    assignee_id if inbox.inbox_members.exists?(user_id: assignee_id) || inbox.account.administrators.exists?(id: assignee_id)
  end

  def sync_roster
    return unless Whatsapp::Session::Registry.groups_enabled?
    return if group_contact.additional_attributes&.dig('group_last_synced_at').present?

    Contacts::SyncGroupJob.perform_later(group_contact, channel: inbox.channel, reroute: true)
  end
end

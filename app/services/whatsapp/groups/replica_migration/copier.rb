# Copies one WhatsApp group's system conversations into its replicas (Whatsapp::Groups::ReplicaMigration),
# in SQL, since a group in 44 inboxes with a long history is tens of thousands of rows.
#
# - Shared content: every message but a reaction or an activity line gets a GroupMessageContent, keyed by
#   its WhatsApp id when live filing would share it by that id (MessageGroupContent), else by
#   `migrated:<system row id>` (a private note, a contact card, a placeholder, a message without an id).
#   The record's file is the system row's own (`attachments_message_id`), and the system row points at it
#   too, so whichever row goes first hands the file to another.
# - Thin rows: each replica gets a row per message, in order, pointing at that record, with the row's
#   own attributes. A reaction and an activity line keep their own text. What one of the account's
#   numbers sent (`sent_via_inbox_id`) is outgoing in that number's replica, and in the others incoming
#   from the number's participant contact and stamped with its inbox (Replicas::ACCOUNT_AUTHOR). A
#   private note goes to one replica only: the first whose inbox its author is a member of, else the first.
# - A quoted reply and a reaction point at the message of their own replica.
class Whatsapp::Groups::ReplicaMigration::Copier # rubocop:disable Metrics/ClassLength
  OUTGOING = Message.message_types[:outgoing]
  INCOMING = Message.message_types[:incoming]
  ACTIVITY = Message.message_types[:activity]
  CONTACT_FILE = Attachment.file_types[:contact]
  MESSAGE_COLUMNS = %w[account_id inbox_id conversation_id message_type created_at updated_at private status source_id content_type
                       content_attributes sender_type sender_id external_source_ids additional_attributes content
                       processed_message_content sentiment group_message_content_id].freeze

  # The system row a copied row came from, kept in its content attributes: a rollback writes back on
  # that row what changed through the replica (ReplicaMigration::Rollback).
  MIGRATED_FROM = 'group_migrated_from'.freeze

  # When a message was sent: the provider's timestamp a live delivery keeps (`external_created_at`), else
  # the row's time, which a history import dates to the send. By the second, which is all a WhatsApp
  # timestamp carries, as Whatsapp::Groups::Admission#admits_history_at? compares it.
  SENT_AT = "COALESCE(to_timestamp(NULLIF((m.content_attributes #>> '{}')::jsonb ->> 'external_created_at', '')::numeric), " \
            'm.created_at)'.freeze

  attr_reader :copied_through

  # `targets` is ReplicaMigration#target_rows: the inbox rows that get a replica and whether the group is
  # off in all of them.
  # `again`: a group moving again (ReplicaCatchUpJob#move_again), which moved first with no conversation.
  # Its replicas are those a newer worker opened since, whatever date a history import gave them (no
  # release had replicas before the move), and each inbox takes only what came from its filing boundary
  # on, as a live delivery there would (#1142).
  def initialize(group_contact, threads, targets, again: false)
    @again = again
    @group_contact = group_contact
    @threads = threads
    @rows = targets[:rows]
    @off = targets[:off]
    @replicas = {}
    @copied_through = nil
  end

  def replica_ids = @replicas.values.flatten.map(&:id)

  # Opens the replicas and copies everything the system conversations hold now. Moving again, the latest
  # conversation takes the replica opened since in an inbox, rather than a second one there (#1142).
  def copy_history
    live = live_replicas
    @reused = []
    @threads.each_with_index do |thread, index|
      @replicas[thread.id] = @rows.map do |row|
        reused = live[row.id] if index == @threads.size - 1
        @reused << reused.id if reused
        reused || open_replica(thread, row)
      end
    end
    @since = boundaries(@replicas.values.flatten) if @again
    copy(after: 0, skip_present: false)
  end

  # Copies what the system conversations received since #copy_history, or since `after`: a WhatsApp
  # message a replica already holds is not copied again.
  def catch_up(after: @copied_through)
    @notes = nil
    copy(after: after || 0, skip_present: true)
  end

  # For a pass over a group moved earlier (Whatsapp::Groups::ReplicaCatchUpJob): the latest replica of
  # each inbox the move opened, which is where what came after it goes. `from_boundary`: each replica
  # takes only what was sent from its inbox's filing boundary (`group_filed_since`) on, as a live
  # delivery there would.
  def adopt(replicas, from_boundary: false)
    latest = replicas.group_by(&:inbox_id).values.map { |same_inbox| same_inbox.max_by(&:id) }
    @rows = latest.filter_map(&:contact_inbox)
    @threads.each { |thread| @replicas[thread.id] = latest }
    @since = boundaries(latest) if from_boundary
  end

  # Opens the replica of an inbox the group was turned on in after the move, for what an older worker
  # filed for it since (Whatsapp::Groups::ReplicaCatchUpJob).
  def open_late(thread, row) = open_replica(thread, row)

  private

  attr_reader :group_contact

  def copy(after:, skip_present:)
    return if @threads.empty?

    ceiling = Message.where(conversation_id: @threads.map(&:id)).maximum(:id)
    return if ceiling.nil? || ceiling <= after

    share_content(after, ceiling)
    @threads.each do |thread|
      @replicas[thread.id].each { |replica| copy_rows(thread, replica, after, ceiling, skip_present) }
    end
    @copied_through = ceiling
  end

  def connection = ActiveRecord::Base.connection

  # Message#content_attributes is stored as a JSON document inside a JSON string, in the compact form the
  # model writes (ActiveRecord::Coders::JSON). It is written here in that same form, built on the system
  # row's own text rather than through jsonb, whose text adds spaces and unescapes: a row whose stored text
  # differs from what the model would write loads as changed, and `lock!` then refuses it.
  def encoded(text_sql) = "to_json(#{text_sql})"

  # The JSON text of a row's content attributes, nil when it holds none.
  def attributes_text(column)
    "(CASE json_typeof(#{column}) WHEN 'string' THEN #{column} #>> '{}' WHEN 'object' THEN #{column}::text END)"
  end

  # The system row's attributes with the move's origin first, and the author of an account echo.
  def copied_attributes(echo)
    inner = attributes_text('m.content_attributes')
    head = "'{\"#{MIGRATED_FROM}\":' || m.id || " \
           "CASE WHEN #{echo} THEN ',\"#{Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR}\":' || m.sent_via_inbox_id ELSE '' END"
    encoded("#{head} || CASE WHEN #{inner} LIKE '{_%}' THEN ',' || substr(#{inner}, 2) ELSE '}' END")
  end

  # The same text with `in_reply_to` pointing at `target_sql`, or without it when `target_sql` is nil. A
  # copied row's origin key comes first, so `in_reply_to` follows a comma; an unescaped quote is never
  # inside a JSON string.
  def replied_attributes(target_sql)
    replacement = target_sql ? "',\"in_reply_to\":' || #{target_sql}" : "''"
    encoded("regexp_replace(#{attributes_text('r.content_attributes')}, ',\"in_reply_to\":(\"[0-9]+\"|[0-9]+)', #{replacement})")
  end

  def quote(value) = connection.quote(value)
  def thread_ids_sql = @threads.map { |thread| Integer(thread.id) }.join(', ')

  # The key a system row's text is shared by: its WhatsApp id when live filing would share it by that id.
  def key_sql
    "CASE WHEN m.source_id IS NOT NULL AND m.source_id <> '' AND NOT m.private " \
      "AND COALESCE((m.content_attributes #>> '{}')::jsonb ->> 'is_unsupported', '') IN ('', 'false') " \
      "AND NOT EXISTS (SELECT 1 FROM attachments a WHERE a.message_id = m.id AND a.file_type = #{CONTACT_FILE}) " \
      "THEN m.source_id ELSE 'migrated:' || m.id END"
  end

  # Rows that keep their own text: a reaction and an activity line.
  def own_text_sql
    "(m.message_type = #{ACTIVITY} OR COALESCE((m.content_attributes #>> '{}')::jsonb ->> 'is_reaction', '') NOT IN ('', 'false'))"
  end

  def share_content(after, ceiling) # rubocop:disable Metrics/MethodLength
    range = "m.conversation_id IN (#{thread_ids_sql}) AND m.id > #{Integer(after)} AND m.id <= #{Integer(ceiling)} AND NOT #{own_text_sql}"
    connection.execute(<<~SQL.squish)
      INSERT INTO group_message_contents (account_id, group_contact_id, source_id, content, processed_message_content,
                                          attachments_message_id, created_at, updated_at)
      SELECT DISTINCT ON (key) account_id, #{Integer(group_contact.id)}, key, content, processed_message_content, holder, NOW(), NOW()
      FROM (
        SELECT m.id, m.account_id, m.content, m.processed_message_content, #{key_sql} AS key,
               CASE WHEN EXISTS (SELECT 1 FROM attachments a WHERE a.message_id = m.id) THEN m.id END AS holder
        FROM messages m WHERE #{range}
      ) source
      ORDER BY key, id
      ON CONFLICT (group_contact_id, source_id) DO UPDATE
        SET attachments_message_id = COALESCE(group_message_contents.attachments_message_id, EXCLUDED.attachments_message_id)
    SQL
    connection.execute(<<~SQL.squish)
      UPDATE messages m SET group_message_content_id = g.id
      FROM group_message_contents g
      WHERE #{range} AND m.group_message_content_id IS NULL
        AND g.group_contact_id = #{Integer(group_contact.id)} AND g.source_id = #{key_sql}
    SQL
  end

  def copy_rows(thread, replica, after, ceiling, skip_present)
    first_new = connection.select_value('SELECT last_value FROM messages_id_seq').to_i
    connection.execute(<<~SQL.squish)
      INSERT INTO messages (#{MESSAGE_COLUMNS.join(', ')})
      SELECT #{select_list(replica)}
      FROM messages m
      LEFT JOIN (#{authors_sql}) authors ON authors.inbox_id = m.sent_via_inbox_id
      WHERE m.conversation_id = #{Integer(thread.id)} AND m.id > #{Integer(after)} AND m.id <= #{Integer(ceiling)}
        AND (NOT m.private OR m.id IN (#{note_ids_for(thread, replica)}))
        #{skip_present || @reused&.include?(replica.id) ? present_filter(replica) : ''}
        #{boundary_filter(replica)}
      ORDER BY m.created_at, m.id
    SQL
    point_replies(replica, first_new)
  end

  # Read now, not from a row loaded before the group's lock was taken.
  def boundaries(replicas)
    since = ContactInbox.where(id: replicas.map(&:contact_inbox_id)).pluck(:id, :group_filed_since).to_h
    replicas.to_h { |replica| [replica.id, since[replica.contact_inbox_id]] }
  end

  def boundary_filter(replica)
    since = @since&.dig(replica.id)
    since ? "AND #{SENT_AT} >= #{quote(since.floor)}" : ''
  end

  def present_filter(replica)
    "AND (m.source_id IS NULL OR m.source_id = '' OR NOT EXISTS (SELECT 1 FROM messages x WHERE x.conversation_id = #{Integer(replica.id)} " \
      'AND x.source_id = m.source_id))'
  end

  def select_list(replica)
    inbox_id = Integer(replica.inbox_id)
    echo = "(m.message_type = #{OUTGOING} AND NOT m.private AND m.sent_via_inbox_id IS NOT NULL AND m.sent_via_inbox_id <> #{inbox_id})"
    [
      'm.account_id', inbox_id, Integer(replica.id),
      "CASE WHEN #{echo} THEN #{INCOMING} ELSE m.message_type END",
      'm.created_at', 'm.updated_at', 'm.private', 'm.status', 'm.source_id', 'm.content_type',
      copied_attributes(echo),
      "CASE WHEN #{echo} THEN (CASE WHEN authors.contact_id IS NULL THEN NULL ELSE 'Contact' END) ELSE m.sender_type END",
      "CASE WHEN #{echo} THEN authors.contact_id ELSE m.sender_id END",
      'm.external_source_ids', 'm.additional_attributes',
      'CASE WHEN m.group_message_content_id IS NULL THEN m.content END',
      'CASE WHEN m.group_message_content_id IS NULL THEN m.processed_message_content END',
      'm.sentiment', 'm.group_message_content_id'
    ].join(', ')
  end

  # A quoted reply or a reaction copied from the system conversation names the system row it answers
  # (`in_reply_to`): it is pointed at the replica's row for the same WhatsApp message, or loses the
  # pointer when the replica has none, rather than naming a conversation nobody sees.
  def point_replies(replica, first_new)
    reply_to = "(r.content_attributes #>> '{}')::jsonb ->> 'in_reply_to'"
    copied = "r.conversation_id = #{Integer(replica.id)} AND r.id > #{Integer(first_new)} AND #{reply_to} ~ '^[0-9]+$'"
    connection.execute(<<~SQL.squish)
      UPDATE messages r SET content_attributes = #{replied_attributes('t.id')}
      FROM messages s
      JOIN LATERAL (SELECT x.id FROM messages x WHERE x.conversation_id = #{Integer(replica.id)} AND x.source_id = s.source_id
                    ORDER BY x.id LIMIT 1) t ON TRUE
      WHERE #{copied} AND s.id = (#{reply_to})::bigint AND s.conversation_id IN (#{thread_ids_sql})
        AND s.source_id IS NOT NULL AND s.source_id <> ''
    SQL
    connection.execute(<<~SQL.squish)
      UPDATE messages r SET content_attributes = #{replied_attributes(nil)}
      FROM messages s
      WHERE #{copied} AND s.id = (#{reply_to})::bigint AND s.conversation_id IN (#{thread_ids_sql})
    SQL
  end

  # The participant contact of each of the account's numbers that wrote in the group, as a derived table.
  def authors_sql
    # Typed: a number whose inbox was deleted has no contact, and a list of only NULLs reads as text.
    pairs = author_contacts.map { |inbox_id, contact_id| "(#{Integer(inbox_id)}::bigint, #{contact_id ? Integer(contact_id) : 'NULL'}::bigint)" }
    return 'SELECT NULL::bigint AS inbox_id, NULL::bigint AS contact_id WHERE FALSE' if pairs.empty?

    "SELECT * FROM (VALUES #{pairs.join(', ')}) AS v(inbox_id, contact_id)"
  end

  def author_contacts
    @author_contacts ||= begin
      ids = Message.where(conversation_id: @threads.map(&:id), message_type: :outgoing).where.not(sent_via_inbox_id: nil)
                   .reorder(nil).distinct.pluck(:sent_via_inbox_id)
      inboxes = Inbox.where(id: ids).includes(:channel).index_by(&:id)
      ids.index_with { |id| participant_for(inboxes[id]) }
    end
  end

  # The contact a number's messages are filed under in a replica of another inbox: the account's contact
  # with that phone, else one created for it, past the callbacks (it is not a customer appearing).
  def participant_for(inbox)
    phone = inbox&.channel.try(:phone_number)
    return if phone.blank?

    variants = Whatsapp::Session::PhoneMatch.variants(phone)
    found = Contact.where(account_id: group_contact.account_id).where.not(group_type: :group)
                   .where("REPLACE(contacts.phone_number, '+', '') IN (?)", variants).order(:id).pick(:id)
    found || Contact.insert!({ account_id: group_contact.account_id, name: inbox.name, phone_number: phone, # rubocop:disable Rails/SkipsModelValidations
                               created_at: Time.current, updated_at: Time.current }, returning: :id).rows.first.first
  end

  def note_ids_for(thread, replica)
    @notes ||= {}
    @notes[thread.id] ||= note_targets(thread)
    ids = @notes[thread.id].select { |_, inbox_id| inbox_id == replica.inbox_id }.keys
    ids.empty? ? 'NULL' : ids.map { |id| Integer(id) }.join(', ')
  end

  # Each private note's replica: the first inbox its author is a member of, else the first. Copying from
  # filing boundaries, only among the inboxes that were filing when the note was written (#1142).
  def note_targets(thread)
    notes = Message.where(conversation_id: thread.id, private: true).pluck(:id, :sender_type, :sender_id, Arel.sql(SENT_AT.gsub('m.', 'messages.')))
    members = inboxes_of(notes.filter_map { |_, type, id| id if type == 'User' })
    notes.each_with_object({}) do |(id, type, user_id, sent_at), targets|
      target = note_target(type == 'User' ? members[user_id] : nil, sent_at)
      targets[id] = target if target
    end
  end

  def note_target(member_of, sent_at)
    eligible = @rows.select { |row| filing_at?(row, sent_at) }.map(&:inbox_id)
    (member_of.to_a & eligible).min || eligible.first
  end

  def filing_at?(row, sent_at)
    since = @since && @replicas.values.flatten.find { |replica| replica.contact_inbox_id == row.id }&.then { |replica| @since[replica.id] }
    since.nil? || sent_at.nil? || sent_at >= since.floor
  end

  # Each user's inboxes among the target rows' they are a member of.
  def inboxes_of(user_ids)
    InboxMember.where(inbox_id: @rows.map(&:inbox_id), user_id: user_ids).pluck(:user_id, :inbox_id)
               .group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
  end

  # The latest replica of each of the target rows, by row id, when moving again.
  def live_replicas
    return {} unless @again

    Conversation.group_replicas.where(contact_id: group_contact.id, contact_inbox_id: @rows.map(&:id))
                .order(:id).index_by(&:contact_inbox_id)
  end

  def open_replica(thread, row)
    now = Time.current
    id = Conversation.insert!(replica_attributes(thread, row).merge(created_at: thread.created_at, updated_at: now), # rubocop:disable Rails/SkipsModelValidations
                              returning: :id).rows.first.first
    copy_labels(thread, id)
    copy_participants(thread, id, row.inbox_id)
    Conversation.find(id)
  end

  # The agents participating in the system conversation who can see the replica's inbox: a member of it
  # or an administrator (ConversationParticipant#ensure_inbox_access).
  def copy_participants(thread, replica_id, inbox_id)
    connection.execute(<<~SQL.squish)
      INSERT INTO conversation_participants (account_id, user_id, conversation_id, created_at, updated_at)
      SELECT p.account_id, p.user_id, #{Integer(replica_id)}, p.created_at, NOW() FROM conversation_participants p
      WHERE p.conversation_id = #{Integer(thread.id)}
        AND (EXISTS (SELECT 1 FROM inbox_members im WHERE im.user_id = p.user_id AND im.inbox_id = #{Integer(inbox_id)})
             OR EXISTS (SELECT 1 FROM account_users au WHERE au.user_id = p.user_id AND au.account_id = p.account_id
                        AND au.role = #{AccountUser.roles[:administrator]}))
      ON CONFLICT DO NOTHING
    SQL
  end

  def replica_attributes(thread, row) # rubocop:disable Metrics/AbcSize
    open = !@off
    {
      account_id: group_contact.account_id, inbox_id: row.inbox_id, contact_id: group_contact.id, contact_inbox_id: row.id,
      group_type: Conversation.group_types[:group], status: open ? thread.status_before_type_cast : Conversation.statuses[:resolved],
      assignee_id: assignable?(thread.assignee_id, row) ? thread.assignee_id : nil, team_id: thread.team_id,
      priority: thread.priority_before_type_cast, snoozed_until: open ? thread.snoozed_until : nil,
      agent_last_seen_at: thread.agent_last_seen_at, assignee_last_seen_at: thread.assignee_last_seen_at,
      contact_last_seen_at: thread.contact_last_seen_at, first_reply_created_at: thread.first_reply_created_at,
      waiting_since: open ? thread.waiting_since : nil, last_activity_at: thread.last_activity_at,
      last_message_at: thread.last_message_at, status_changed_at: thread.status_changed_at,
      cached_label_list: thread.cached_label_list, custom_attributes: thread.custom_attributes.to_h,
      additional_attributes: thread.additional_attributes.to_h.merge(ConversationGroupReplica::MARKER => true)
    }
  end

  # Who could be assigned to the inbox's conversations: its members and the administrators.
  def assignable?(user_id, row)
    return false if user_id.nil?

    InboxMember.exists?(inbox_id: row.inbox_id, user_id: user_id) ||
      AccountUser.exists?(account_id: group_contact.account_id, user_id: user_id, role: :administrator)
  end

  def copy_labels(thread, replica_id)
    connection.execute(<<~SQL.squish)
      INSERT INTO taggings (tag_id, taggable_type, taggable_id, tagger_type, tagger_id, context, created_at)
      SELECT tag_id, taggable_type, #{Integer(replica_id)}, tagger_type, tagger_id, context, NOW()
      FROM taggings WHERE taggable_type = 'Conversation' AND taggable_id = #{Integer(thread.id)}
      ON CONFLICT DO NOTHING
    SQL
  end
end

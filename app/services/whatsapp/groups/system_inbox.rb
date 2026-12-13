# The hidden inbox the releases from #1050 to #1129 kept each account's WhatsApp group conversations
# in. Since checkpoint 4 (#1138) a group lives in its replicas (Whatsapp::Groups::Replicas), and this
# inbox is only a staging area nobody sees: the group's row here carries its filing boundary, and a
# group the upgrade has not moved yet (a failed move, or a restore from .156.1 or .177.1 still waiting,
# Whatsapp::Groups::Replicas.standing) files here until it moves. Its conversations and the
# conversations it held before the move stay, unseen (Account#conversations leaves them out), for the
# rollback of the move (Whatsapp::Groups::ReplicaMigration::Rollback).
#
# It has no number, no agents, no bot, no working hours, no assignment and no automatic messages. It
# is built on the API channel, which talks to no provider, and Account#inboxes leaves it out, so no
# listing, settings page, channel picker or inbox filter shows it.
module Whatsapp::Groups::SystemInbox
  # Nameless: code that prints an inbox straight from the model shows nothing internal (#1100).
  NAME = ''.freeze
  # How it is set up, on top of the columns' defaults: nothing a real inbox does for its
  # conversations (assignment, greeting, CSAT, working hours, email collection) runs here.
  SETTINGS = {
    enable_auto_assignment: false, greeting_enabled: false, csat_survey_enabled: false, working_hours_enabled: false,
    enable_email_collect: false, lock_to_single_conversation: true, allow_messages_after_resolved: true
  }.freeze

  module_function

  # The account's system inbox, created the first time a group is turned on. Written past the
  # inbox callbacks: it is not an inbox anyone added, so it neither counts against the plan's limit
  # nor announces itself as a new inbox.
  def for!(account)
    find(account) || create(account)
  end

  def find(account)
    Inbox.find_by(account_id: account.id, whatsapp_groups_system: true)
  end

  # The group's row in the system inbox, which holds its conversation. Created with the inbox.
  # A row holding an id that addresses no group (taken before a member row had the group's id) is
  # given the group's id the next time the group is turned on.
  def row_for!(group_contact)
    Whatsapp::Groups::Replicas.forget(group_contact)
    inbox = for!(group_contact.account)
    readdress(group_row(group_contact, inbox) || create_row(group_contact, inbox), group_contact)
  end

  # In a savepoint, as find_or_create_by! took it: a row another process created first aborts only the insert.
  def create_row(group_contact, inbox)
    ContactInbox.transaction(requires_new: true) do
      ContactInbox.create!(contact: group_contact, inbox: inbox, source_id: group_source_id(group_contact))
    end
  rescue ActiveRecord::RecordNotUnique
    group_row(group_contact, inbox) || raise
  end

  def readdress(row, group_contact)
    return row if addresses_a_group?(row)

    source_id = group_source_id(group_contact)
    row.update!(source_id: source_id) if Whatsapp::Groups::SendAs.addresses_group?(group_contact, source_id)
    row
  end

  # Nil for a group that was never turned on anywhere.
  def row_for(group_contact) = (inbox = find(group_contact.account)) && group_row(group_contact, inbox)

  # An install back from .177.1 or .156.1 can hold a second row of the group here, with a generated
  # source id (#1097). The row that addresses the group is the group's, else the oldest: never
  # whichever the database hands back first, which once readdressed collided with the group's own (#1160).
  def group_row(group_contact, inbox)
    ContactInbox.where(contact_id: group_contact.id, inbox_id: inbox.id).min_by { |row| [addresses_a_group?(row) ? 0 : 1, row.id] }
  end

  def addresses_a_group?(row) = row.source_id.to_s.split('@').first&.match?(Whatsapp::Groups::SendAs::GROUP_ID)

  def system?(inbox) = inbox.present? && inbox.whatsapp_groups_system?

  # Serializes everything that decides whether the group's messages are kept and what is filed in
  # its conversation: every delivery, through whichever member number, and every change of where
  # the group is on. Nothing to serialize for a group never turned on: it files nothing. Reentrant,
  # since a change of membership can run inside a delivery that already holds it.
  def under_group_lock(group_contact, ttl: Whatsapp::Session::Inbound::Locks::CHAT_LOCK_TTL, &)
    # A group moved to replicas keeps its row here for a rollback, and files under its replicas' locks.
    return under_replica_locks(group_contact, ttl: ttl, &) if Whatsapp::Groups::Replicas.group?(group_contact)

    row = row_for(group_contact)
    return yield if row.nil?

    key = [row.inbox_id, row.source_id]
    held = (Thread.current[:whatsapp_group_locks] ||= Set.new)
    return yield if held.include?(key)

    Whatsapp::Session::Inbound::Locks.with_chat_lock(row.inbox, row.source_id, wait: Whatsapp::Groups::Admission::LOCK_WAIT, ttl: ttl) do
      held << key
      yield
    ensure
      held.delete(key)
    end
  end

  # Runs a change that may make the group kept again (turned on where it was off everywhere, or a
  # number coming back to a group no other number kept) and, when it does, moves the boundary to
  # `since`: what the group sent while nothing kept it is not kept, whether a live delivery that
  # was queued or a history import brings it. Called under the group's lock.
  #
  # The boundary only moves forward. A `since` before it (a group shown from a gap that started
  # before an unblock, Contact#restart_group_filing) keeps the boundary where it is: messages are
  # lost rather than kept from a period the group was not to be kept in.
  def resume_filing!(group_contact, since: Time.current)
    # One transaction: a change that is kept without its boundary would let an import file what the
    # group sent while it was off.
    ContactInbox.transaction do
      was_filed = Whatsapp::Groups::Admission.kept?(group_contact)
      result = yield
      move_boundary!(row_for!(group_contact), since) if !was_filed && Whatsapp::Groups::Admission.kept?(group_contact)
      result
    end
  end

  # A group filed in replicas has no group lock: a change to its membership takes every member's
  # replica lock (Whatsapp::Groups::ReplicaFiling#with_replica_lock), in inbox order, so no inbox files
  # in the middle of it.
  def under_replica_locks(group_contact, ttl:, &block)
    rows = ContactInbox.where(contact_id: group_contact.id).where.not(source_id: [nil, '']).includes(:inbox).order(:inbox_id).to_a
    rows.reverse.reduce(block) { |inner, row| -> { with_replica_lock(row.inbox, row.source_id, ttl: ttl, &inner) } }.call
  end

  # One inbox's lock on its replica of the group, which a thread already holding it does not wait on.
  def with_replica_lock(inbox, source_id, ttl:)
    name = "replica:#{source_id}"
    key = [inbox.id, name]
    held = (Thread.current[:whatsapp_group_locks] ||= Set.new)
    return yield if held.include?(key)

    Whatsapp::Session::Inbound::Locks.with_chat_lock(inbox, name, wait: Whatsapp::Groups::Admission::LOCK_WAIT, ttl: ttl) do
      held << key
      yield
    ensure
      held.delete(key)
    end
  end

  # Moves the group's boundary to `since`, never back.
  def move_boundary!(row, since)
    current = row.group_filed_since
    row.update!(group_filed_since: since) if current.nil? || since > current
  end

  # The group's id with no server, as a WhatsApp member's row holds it. Never another channel's row
  # of the contact, nor a member row whose source id addresses no group (a phone number).
  def group_source_id(group_contact)
    ContactInbox.joins(:inbox).where(contact_id: group_contact.id, inboxes: { channel_type: 'Channel::Whatsapp' })
                .where.not(source_id: [nil, '']).order(:id).pluck(:source_id)
                .find { |source_id| Whatsapp::Groups::SendAs.addresses_group?(group_contact, source_id) } ||
      group_contact.identifier.to_s.split('@').first
  end

  def create(account)
    Inbox.transaction(requires_new: true) do
      channel = Channel::Api.create!(account: account)
      now = Time.current
      # rubocop:disable Rails/SkipsModelValidations
      id = Inbox.insert!(
        { account_id: account.id, name: NAME, channel_type: channel.class.name, channel_id: channel.id,
          whatsapp_groups_system: true, created_at: now, updated_at: now, **SETTINGS },
        returning: :id
      ).first['id']
      # rubocop:enable Rails/SkipsModelValidations
      Inbox.find(id)
    end
  rescue ActiveRecord::RecordNotUnique
    find(account)
  end
end

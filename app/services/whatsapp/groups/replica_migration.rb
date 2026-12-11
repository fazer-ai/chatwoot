# Moves every WhatsApp group the account's system inbox holds to replicas (#1127, checkpoint 3, #1134).
# Run once by MigrateWhatsappGroupsToReplicas, again after a deferred upgrade restore
# (Whatsapp::Groups::UpgradeRestoreJob), and safe to run again: a group already moved is skipped.
#
# For each group:
#
# - A replica is opened in every real inbox the group is seen through (Whatsapp::Groups::UpgradeRestore::Audience.visible_rows: on
#   there, the number still in the group, a provider that handles groups), one per system conversation.
#   A group with a system conversation that is seen through none gets one resolved replica, in the inbox
#   of its oldest membership, so its history stays reachable. A group with no real inbox left gets none.
# - Every replica gets the whole history as thin rows (ReplicaMigration::Copier): text and file stay once,
#   in a GroupMessageContent whose file is the system row's, so nothing is copied or downloaded again.
# - The system conversation's handling (status, assignee where they can still be assigned, team,
#   labels, priority, snooze, reading state) goes to every replica.
# - The move is recorded (WhatsappGroupReplicaMigration), and from then on the group files in its
#   replicas (Whatsapp::Groups::Replicas). Its system conversation stays as it was, for a rollback
#   (ReplicaMigration::Rollback), hidden from everyone and closed to replies.
#
# Written past the model callbacks: the replicas are the group's conversation moving, not a customer
# opening one, so no webhook, automation, bot or notification fires. Each group moves in a transaction of
# its own. The history is copied without holding the group's lock, and what the system inbox received
# meanwhile is copied under it, right before the record, so a delivery waits for the short last step
# only. A group that fails is rolled back alone, keeps filing in the system inbox, and makes the run raise
# at the end (Incomplete), after the others, so the deploy stops where it is seen.
class Whatsapp::Groups::ReplicaMigration
  class Incomplete < StandardError; end
  # The inboxes the group is seen through changed while its history was copied (an administrator turned
  # it on or off there): the group's move is undone and starts over, so no replica publishes the history
  # in an inbox chosen before the change (#1142).
  class TargetsChanged < StandardError; end

  LOCK_ATTEMPTS = 3

  # `again`: the groups named move even when already recorded (a group that moved with no conversation
  # and got one since, Whatsapp::Groups::ReplicaCatchUpJob); the old record goes in the same transaction.
  def initialize(group_ids: nil, again: false)
    @group_ids = group_ids
    @again = again
  end

  # Whether some group is still filed in a system inbox and has not moved: one a worker of the previous
  # release turned on during the deploy, or the whole installation's while groups were off.
  def self.pending?
    new.send(:pending_groups).exists?
  end

  # Automation runs still waiting on a system conversation, which nothing acts on any more: dropped, as
  # Whatsapp::Groups::HistoryMerge::Dependents does for a conversation it retires.
  def self.disarm(thread_ids)
    AutomationRulePendingExecution.where(conversation_id: thread_ids).delete_all
  end

  # The rows the move copied from a system row (Copier::MIGRATED_FROM), in the group's replicas.
  def self.copies_of(message)
    group_contact = message.conversation&.contact
    return Message.none unless group_contact&.group_type_group? && WhatsappGroupReplicaMigration.ready?

    Message.where(conversation_id: Conversation.group_replicas.where(contact_id: group_contact.id).select(:id))
           .where("(messages.content_attributes #>> '{}')::jsonb ->> :key = :id", key: Copier::MIGRATED_FROM, id: message.id.to_s)
  end

  # The groups moved by this run. None while groups are off in the installation: what an inbox's agents
  # could see then is not the group's, so nothing moves and nothing is recorded until they are back on
  # (Internal::TriggerHourlyScheduledItemsJob runs it again then).
  def perform
    return [] unless Whatsapp::Session::Registry.groups_enabled?

    moved = []
    failed = []
    pending_groups.find_each do |group_contact|
      migrate_safely(group_contact) ? moved << group_contact.id : failed << group_contact.id
    end
    Whatsapp::Groups::ReplicaMigration::Rules.new(account_ids: rule_account_ids).perform
    raise Incomplete, "WhatsApp groups not moved to replicas, contact ids: #{failed.join(', ')}. Run the migration again." if failed.any?

    moved
  end

  private

  # The accounts whose rules the run rewrites: every account, or the accounts of the groups named.
  def rule_account_ids
    @group_ids && Contact.where(id: @group_ids).distinct.pluck(:account_id)
  end

  def pending_groups
    scope = Contact.group_type_group
                   .where(id: ContactInbox.where(inbox_id: Inbox.where(whatsapp_groups_system: true).select(:id)).select(:contact_id))
    scope = scope.where.not(id: WhatsappGroupReplicaMigration.select(:group_contact_id)) unless @again
    @group_ids ? scope.where(id: @group_ids) : scope
  end

  def migrate_safely(group_contact)
    attempts = 0
    begin
      attempts += 1
      migrate(group_contact)
      true
    rescue Whatsapp::Session::Inbound::Locks::Busy, TargetsChanged
      retry if attempts < LOCK_ATTEMPTS
      raise
    end
  rescue StandardError => e
    Rails.logger.error("[Whatsapp::Groups::ReplicaMigration] group contact ##{group_contact.id}: #{e.class}: #{e.message}")
    ChatwootExceptionTracker.new(e, account: group_contact.account).capture_exception
    false
  end

  def migrate(group_contact)
    first_move = moved_at(group_contact)
    system_inbox = Whatsapp::Groups::SystemInbox.find(group_contact.account)
    threads = Conversation.where(inbox_id: system_inbox.id, contact_id: group_contact.id).order(:id).to_a
    rows = target_rows(group_contact, threads.any?)

    Conversation.transaction do
      copier = Whatsapp::Groups::ReplicaMigration::Copier.new(group_contact, threads, rows, again: first_move.present?)
      copier.copy_history
      Whatsapp::Groups::SystemInbox.under_group_lock(group_contact) do
        raise TargetsChanged unless same_targets?(rows, target_rows(group_contact, threads.any?))

        cut_over(group_contact, threads, rows[:rows], copier, first_move)
      end
    end
    Whatsapp::Groups::Replicas.forget(group_contact)
  end

  # Under the group's lock: what the system inbox received meanwhile, the scheduled replies, the
  # automation runs left waiting, the filing boundary, and the record that switches the group over.
  def cut_over(group_contact, threads, rows, copier, first_move)
    copier.catch_up
    Whatsapp::Groups::ReplicaMigration::Schedules.new.forward(threads, Conversation.where(id: copier.replica_ids).to_a)
    self.class.disarm(threads.map(&:id))
    carry_boundary(group_contact, rows)
    record!(group_contact, threads, copier, first_move)
  end

  # Moving again, every replica the group got since its first move, an inbox it was turned off in since
  # included: a rollback gives back what they received (#1142). No release had replicas before the move.
  def opened_since(group_contact, first_move)
    first_move ? Conversation.group_replicas.where(contact_id: group_contact.id).pluck(:id) : []
  end

  # When the group moved first, for a move again.
  def moved_at(group_contact)
    WhatsappGroupReplicaMigration.where(group_contact_id: group_contact.id).pick(:migrated_at) if @again
  end

  def same_targets?(chosen, now)
    chosen[:off] == now[:off] && boundaries(chosen) == boundaries(now)
  end

  def boundaries(targets) = targets[:rows].map { |row| [row.id, row.group_filed_since&.to_i] }

  # The rows of the inboxes that get a replica, and whether the group is off in all of them.
  def target_rows(group_contact, any_thread)
    seen_through = Whatsapp::Groups::UpgradeRestore::Audience.visible_rows.where(contact_id: group_contact.id).includes(:inbox).order(:inbox_id).to_a
    return { rows: seen_through, off: false } if seen_through.any? || !any_thread

    oldest = ContactInbox.joins(:inbox).where(contact_id: group_contact.id)
                         .where(inboxes: { channel_type: 'Channel::Whatsapp', whatsapp_groups_system: false })
                         .order(:created_at, :id).first
    { rows: Array(oldest), off: true }
  end

  # Since when the group is kept (`group_filed_since`) moves from its system row to the rows of the inboxes
  # it now files through, never back: a history import or a queued delivery from before stays out.
  def carry_boundary(group_contact, rows)
    system_rows = ContactInbox.where(inbox_id: Whatsapp::Groups::UpgradeRestore::Audience.system_inbox_ids, contact_id: group_contact.id)
    since = system_rows.maximum(:group_filed_since)
    return if since.nil? || rows.empty?

    ContactInbox.where(id: rows.map(&:id)).where('group_filed_since IS NULL OR group_filed_since < ?', since)
                .update_all(group_filed_since: since) # rubocop:disable Rails/SkipsModelValidations
  end

  # Moving again keeps the time of the first move: what a replica received from then on is what a
  # rollback gives back (#1142).
  def record!(group_contact, threads, copier, first_move)
    WhatsappGroupReplicaMigration.where(group_contact_id: group_contact.id).delete_all if @again
    WhatsappGroupReplicaMigration.create!(
      account_id: group_contact.account_id, group_contact_id: group_contact.id, system_conversation_ids: threads.map(&:id),
      replica_conversation_ids: copier.replica_ids | opened_since(group_contact, first_move),
      copied_through_message_id: copier.copied_through, migrated_at: first_move || Time.current
    )
  end
end

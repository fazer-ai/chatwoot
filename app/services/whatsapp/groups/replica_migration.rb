# Moves every WhatsApp group the account's system inbox holds to replicas (#1127, checkpoint 3, #1134).
# Run once by MigrateWhatsappGroupsToReplicas, again after a deferred upgrade restore
# (Whatsapp::Groups::UpgradeRestoreJob), and safe to run again: a group already moved is skipped.
#
# For each group:
#
# - A replica is opened in every real inbox the group is seen through (GroupAudience.visible_rows: on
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

  LOCK_ATTEMPTS = 3

  def initialize(group_ids: nil)
    @group_ids = group_ids
  end

  # The groups moved by this run.
  def perform
    moved = []
    failed = []
    pending_groups.find_each do |group_contact|
      migrate_safely(group_contact) ? moved << group_contact.id : failed << group_contact.id
    end
    Whatsapp::Groups::ReplicaMigration::Rules.new.perform
    raise Incomplete, "WhatsApp groups not moved to replicas, contact ids: #{failed.join(', ')}. Run the migration again." if failed.any?

    moved
  end

  private

  def pending_groups
    scope = Contact.group_type_group
                   .where(id: ContactInbox.where(inbox_id: Inbox.where(whatsapp_groups_system: true).select(:id)).select(:contact_id))
                   .where.not(id: WhatsappGroupReplicaMigration.select(:group_contact_id))
    @group_ids ? scope.where(id: @group_ids) : scope
  end

  def migrate_safely(group_contact)
    attempts = 0
    begin
      attempts += 1
      migrate(group_contact)
      true
    rescue Whatsapp::Session::Inbound::Locks::Busy
      retry if attempts < LOCK_ATTEMPTS
      raise
    end
  rescue StandardError => e
    Rails.logger.error("[Whatsapp::Groups::ReplicaMigration] group contact ##{group_contact.id}: #{e.class}: #{e.message}")
    ChatwootExceptionTracker.new(e, account: group_contact.account).capture_exception
    false
  end

  def migrate(group_contact)
    system_inbox = Whatsapp::Groups::SystemInbox.find(group_contact.account)
    threads = Conversation.where(inbox_id: system_inbox.id, contact_id: group_contact.id).order(:id).to_a
    rows = target_rows(group_contact, threads.any?)

    Conversation.transaction do
      copier = Whatsapp::Groups::ReplicaMigration::Copier.new(group_contact, threads, rows)
      copier.copy_history
      Whatsapp::Groups::SystemInbox.under_group_lock(group_contact) do
        copier.catch_up
        Whatsapp::Groups::ReplicaMigration::Schedules.new.forward(threads, Conversation.where(id: copier.replica_ids).to_a)
        record!(group_contact, threads, copier)
      end
    end
    Whatsapp::Groups::Replicas.forget(group_contact)
  end

  # The rows of the inboxes that get a replica, and whether the group is off in all of them.
  def target_rows(group_contact, any_thread)
    seen_through = GroupAudience.visible_rows.where(contact_id: group_contact.id).includes(:inbox).order(:inbox_id).to_a
    return { rows: seen_through, off: false } if seen_through.any? || !any_thread

    oldest = ContactInbox.joins(:inbox).where(contact_id: group_contact.id)
                         .where(inboxes: { channel_type: 'Channel::Whatsapp', whatsapp_groups_system: false })
                         .order(:created_at, :id).first
    { rows: Array(oldest), off: true }
  end

  def record!(group_contact, threads, copier)
    WhatsappGroupReplicaMigration.create!(
      account_id: group_contact.account_id, group_contact_id: group_contact.id, system_conversation_ids: threads.map(&:id),
      replica_conversation_ids: copier.replica_ids, copied_through_message_id: copier.copied_through, migrated_at: Time.current
    )
  end
end

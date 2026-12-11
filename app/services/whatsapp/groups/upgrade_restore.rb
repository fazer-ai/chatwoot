# Carries the WhatsApp groups an installation was using across the move to one conversation per
# group in the account's system inbox (#1050, #1083). Run once by RestoreWhatsappGroupsAfterUpgrade,
# and safe to run again: what it already did leaves nothing for it to find.
#
# A group in use is turned on, through Whatsapp::Groups::Enable as the Groups tab switch does, in
# each real inbox that holds a conversation of it (the evidence an installation that already
# upgraded still has), and in each one AddWhatsappGroupsSystemInbox kept it on in from the owner
# model, which that migration leaves on with no row in the system inbox. Never where the number left
# the group, nor where an administrator turned it off by hand after the upgrade. Nothing is turned
# off. Then its history moves into its one conversation (Whatsapp::Groups::HistoryMerge), the
# history of a group the number left included. A run that leaves any group unrestored raises at the
# end (Incomplete), after trying every other group, so the migration fails where it is seen.
#
# An installation that went back to .177.1 after .178 (#1097) also has the system inbox as that
# release left it, shown there as an ordinary inbox: it is put back first
# (Whatsapp::Groups::UpgradeRestore::SystemInboxReset), and a group it holds two conversations of
# is merged too. Once every group is restored, an assignee who no longer sees a group's
# conversation (a member of the system inbox, which no longer has any) is released, as turning a
# group off does (Whatsapp::Groups::Disable).
#
# With WhatsApp groups off no history is moved: only an administrator sees a group's conversation then,
# and the agents who read the history in their inbox before the upgrade would lose it. The run is
# recorded as deferred instead, and Internal::TriggerHourlyScheduledItemsJob runs it again once
# groups are on.
class Whatsapp::Groups::UpgradeRestore
  DEFERRED = 'WHATSAPP_GROUPS_UPGRADE_RESTORE_DEFERRED'.freeze
  # Recorded by RecordWhatsappGroupsV3BeforeUpgrade on an installation that ran WhatsApp groups v3
  # (.178, .157) before this upgrade: an administrator there already chose where each group is on (#1097).
  V3_BEFORE_UPGRADE = 'WHATSAPP_GROUPS_V3_BEFORE_UPGRADE'.freeze

  def self.deferred? = InstallationConfig.exists?(name: DEFERRED)

  # Raised at the end of a run that left groups unrestored, so the migration fails where it can be
  # seen instead of passing with groups half done. Each failed group is logged on its own.
  class Incomplete < StandardError; end

  def perform
    Inbox.where(whatsapp_groups_system: true).order(:id).find_each { |inbox| Whatsapp::Groups::UpgradeRestore::SystemInboxReset.new(inbox).perform }
    return defer unless Whatsapp::Session::Registry.groups_enabled?

    failed = []
    group_ids.each_slice(100) do |ids|
      Contact.where(id: ids).order(:id).each { |group_contact| failed << group_contact.id unless restore_safely(group_contact) }
    end
    release_unseen_assignees(failed)
    raise Incomplete, "WhatsApp groups not restored, contact ids: #{failed.join(', ')}. Run Whatsapp::Groups::UpgradeRestoreJob again." if failed.any?

    InstallationConfig.where(name: DEFERRED).delete_all
  end

  private

  def defer
    InstallationConfig.find_or_create_by!(name: DEFERRED) { |config| config.value = true } if group_ids.any?
  end

  def group_ids
    with_threads = Conversation.group_type_group.where(inbox_id: real_inbox_ids).where.not(contact_id: replica_groups).select(:contact_id)
    groups = Contact.group_type_group
    # A group already moved to replicas (#1134) keeps its system conversations for a rollback, untouched.
    groups.where(id: with_threads).or(groups.where(id: kept_by_migration)).or(groups.where(id: split_in_system))
          .where.not(id: WhatsappGroupReplicaMigration.group_ids).order(:id).pluck(:id)
  end

  # A group filed in replicas (Whatsapp::Groups::Replicas) has threads in real inboxes and rows on
  # there with no system-inbox row by design: nothing of it is a thread to restore.
  def replica_groups = Conversation.group_replicas.select(:contact_id)

  def kept_by_migration
    ContactInbox.group_enabled.where(inbox_id: real_inbox_ids)
                .where.not(contact_id: ContactInbox.where(inbox_id: system_inbox_ids).select(:contact_id))
                .where.not(contact_id: replica_groups)
                .select(:contact_id)
  end

  # A group with more than one conversation in the system inbox, which .177.1 can leave (#1097), one
  # opened there by hand not typed as a group's included, or whose only one there was opened by hand:
  # untyped, or filed under a row of the system inbox that names no group (a generated source id),
  # which a delivery that retyped it before this run leaves as it was.
  def split_in_system
    Conversation.where(inbox_id: system_inbox_ids, contact_id: Contact.group_type_group.select(:id))
                .left_joins(:contact_inbox)
                .group(:contact_id)
                .having('COUNT(*) > 1 OR BOOL_OR(conversations.group_type <> ?) OR BOOL_OR(COALESCE(contact_inboxes.source_id, \'\') !~ ?)',
                        Conversation.group_types[:group], GROUP_ROW)
                .select(:contact_id)
  end

  # The source id of a group's row in the system inbox (Whatsapp::Groups::SendAs::GROUP_ID, then any domain).
  GROUP_ROW = '^([0-9]{16,}|[0-9]+-[0-9]+)(@.*)?$'.freeze

  # Asked of the conversation policy, as Whatsapp::Groups::Disable asks it. Runs with groups on only,
  # since #perform defers the whole restore while they are off: then nobody but an administrator sees
  # a group's conversation, and turning them back on must find the assignees where they were.
  # A group that could not be restored is left out: its audience is not complete yet, and the retry
  # must find its assignee where it was.
  def release_unseen_assignees(failed)
    conversations = Conversation.group_type_group.where(inbox_id: system_inbox_ids).where.not(assignee_id: nil)
    conversations = conversations.where.not(contact_id: WhatsappGroupReplicaMigration.group_ids)
    conversations.where.not(contact_id: failed).includes(:assignee).find_each do |conversation|
      next if Whatsapp::Groups::UpgradeRestore::Audience.sees?(conversation.assignee, conversation)

      Whatsapp::Groups::Disable.quietly(announce: true) { conversation.update!(assignee_id: nil) }
    end
  end

  # One group that cannot be restored does not hold the others back, and a rerun tries it again.
  # True when it was restored. A live delivery holding the group's lock makes it wait, a few times, before giving up on it.
  LOCK_ATTEMPTS = 3

  def restore_safely(group_contact)
    attempts = 0
    begin
      attempts += 1
      restore(group_contact)
      true
    rescue Whatsapp::Session::Inbound::Locks::Busy
      retry if attempts < LOCK_ATTEMPTS
      raise
    end
  rescue StandardError => e
    Rails.logger.error("[Whatsapp::Groups::UpgradeRestore] group contact ##{group_contact.id}: #{e.class}: #{e.message}")
    ChatwootExceptionTracker.new(e, account: group_contact.account).capture_exception
    false
  end

  def restore(group_contact)
    upgraded_at = upgraded_at(group_contact.account)
    # One transaction: the flag the migration left is the only sign a row is to be turned on, so it
    # is reset only together with the turn on that replaces it. A run that stops half way (a busy
    # lock, a crash) leaves it as it was, system row included, for the next run to find.
    ContactInbox.transaction do
      filed_since = legacy_boundary(group_contact)
      rows_to_turn_on(group_contact, upgraded_at).each { |row| turn_on(row, filed_since) }
    end

    merged_from = Whatsapp::Groups::HistoryMerge.new(group_contact).perform
    Whatsapp::Groups::AudienceChange.new(group_contact: group_contact, turned_off: merged_from).perform unless merged_from.nil?
  end

  def rows_to_turn_on(group_contact, upgraded_at)
    real_rows = ContactInbox.where(contact_id: group_contact.id, inbox_id: real_inbox_ids).order(:id)
    kept_by_migration = Whatsapp::Groups::SystemInbox.row_for(group_contact).nil? ? real_rows.group_enabled.to_a : []
    in_use = real_rows.where(inbox_id: group_contact.conversations.group_type_group.select(:inbox_id))
    # On an installation that ran v3 (.178, .157, then maybe back to .177.1 or .156.1), each group is
    # on where the administrator turned it on: an inbox left off there keeps an old conversation of the
    # group from before, which is no sign it is in use, and turning it on would show the group to that
    # inbox's agents (#1097, decided by Gabriel on 10/12/2026).
    in_use = (chosen_in_v3? ? in_use.group_enabled : in_use).to_a
    # What the migration kept on is turned on again through Enable, which does what the flag alone did
    # not: the system inbox, the filing boundary, who sees it. Nothing kept it meanwhile: with no row in
    # the system inbox nothing of the group is filed nor seen.
    ContactInbox.where(id: kept_by_migration.map(&:id)).update_all(group_enabled: false) # rubocop:disable Rails/SkipsModelValidations

    (kept_by_migration + in_use).uniq(&:id).reject { |row| turned_off_after_upgrade?(row, upgraded_at) }
  end

  # Enable refuses a number that left the group, or a provider that takes no part in groups.
  def turn_on(row, filed_since)
    Whatsapp::Groups::Enable.new(contact_inbox: row.reload, filed_since: filed_since).perform
  rescue Whatsapp::Groups::Enable::NotAMember
    nil
  end

  # Where the group was filed from before the upgrade, so a message sent before the deploy and
  # delivered after it is still kept: the owner model's boundary (`group_filed_since` on the owner's
  # row, the latest one when ownership moved), else, for the model before it, which kept a group
  # with no boundary, its last activity. Enable never takes it back past a turn off by hand, and the
  # boundary of a group already kept in the system inbox does not move.
  def legacy_boundary(group_contact)
    rows = ContactInbox.where(contact_id: group_contact.id, inbox_id: real_inbox_ids)
    rows.maximum(:group_filed_since) ||
      group_contact.conversations.group_type_group.where(inbox_id: real_inbox_ids).maximum(:last_activity_at)
  end

  # Whatsapp::Groups::Disable stamps `group_hidden_at`, and only a group turned on after the upgrade
  # can be turned off, which the system inbox predates. A stamp from before it is the owner model's,
  # which this release does not read.
  def turned_off_after_upgrade?(row, upgraded_at)
    upgraded_at.present? && row.group_hidden_at.present? && row.group_hidden_at >= upgraded_at
  end

  # When the account's system inbox was created, read before this run creates it: nil means no
  # group was turned on in it since the upgrade, so none was turned off by hand either.
  def upgraded_at(account)
    @upgraded_at ||= {}
    return @upgraded_at[account.id] if @upgraded_at.key?(account.id)

    @upgraded_at[account.id] = Whatsapp::Groups::SystemInbox.find(account)&.created_at
  end

  def chosen_in_v3? = @chosen_in_v3.nil? ? (@chosen_in_v3 = InstallationConfig.exists?(name: V3_BEFORE_UPGRADE)) : @chosen_in_v3

  def real_inbox_ids = Inbox.where(channel_type: 'Channel::Whatsapp', whatsapp_groups_system: false).select(:id)
  def system_inbox_ids = Inbox.where(whatsapp_groups_system: true).select(:id)
end

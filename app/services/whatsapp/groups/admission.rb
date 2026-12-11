# Decides what happens to something a WhatsApp group sent, as delivered by one inbox whose number
# is in the group. Every path a group message or group event enters by asks this before it creates
# a conversation, a message or a participant contact: the Baileys handlers, the session handlers
# and both history importers.
#
# A group's messages are kept while the group is on in at least one inbox whose number is still in
# it (`kept?`). Off everywhere, nothing is filed: the delivering inbox only records that it is in
# the group and when the group last spoke there, which is what lists it in the inbox's Groups tab.
# While it is kept, everything is filed once, in the group's one conversation in the account's
# system inbox (Whatsapp::Groups::SystemInbox), whichever member number delivered it, the ones the
# group is off in included. A WhatsApp message id is the same for every participant, so the first
# delivery writes and the others find it already stored.
#
# A group that files in replicas (Whatsapp::Groups::Replicas, #1128) is decided per inbox instead:
# what this inbox's number delivers is filed in this inbox's replica, a normal conversation of the
# inbox, while the group is on here. Each inbox files its own copy under its own chat lock, and the
# copies share their content through GroupMessageContent.
class Whatsapp::Groups::Admission
  include Whatsapp::Groups::ReplicaFiling

  LOCK_WAIT = 5.seconds
  # Stamped on a filed message with the inbox that delivered it, which is where its file is fetched.
  DELIVERED_BY = 'group_delivered_by_inbox_id'.freeze

  attr_reader :inbox, :group_contact_inbox

  def initialize(inbox:, group_contact_inbox:)
    @inbox = inbox
    @group_contact_inbox = group_contact_inbox
  end

  def group_contact = group_contact_inbox.contact

  # Whether this group files in replicas rather than in the system inbox.
  def replica?
    return @replica if defined?(@replica)

    @replica = Whatsapp::Groups::Replicas.group?(group_contact)
  end

  # The inbox a filed message goes into: this one for a replica, the system inbox otherwise.
  def filing_inbox = replica? ? inbox : system_inbox

  # Throttled to a minute: a busy group would otherwise write the row on every message, and
  # the tab only shows how recent the activity is.
  def record_activity!(at: Time.current)
    last = group_contact_inbox.group_last_activity_at
    return if last.present? && last > at - 1.minute

    group_contact_inbox.update_columns(group_last_activity_at: at) # rubocop:disable Rails/SkipsModelValidations
    describe_unless_named
  end

  # What every message of the group that is news to the inbox does first: records the activity
  # and, for a group this inbox lists for the first time, shows it here when the inbox is set to
  # show new groups (Whatsapp::Groups::AutoShow). A live delivery, and the gap an import fills
  # after the inbox was offline. Never an archive: old history shows no group. Asked before
  # whether the group is filed.
  def record_message!(sent_at:, at: Time.current)
    record_activity!(at: at)
    refresh! if Whatsapp::Groups::AutoShow.new(self).perform(sent_at: sent_at)
  end

  # A group known only by its number gets its name read once a day at most, so the tab can
  # say which group it is without the roster sync a group that is off must not run. A named group
  # whose creation is unknown is read once, for the order of the tab: a provider that does not
  # report the creation is not asked again.
  def describe_unless_named
    described_at = group_contact.additional_attributes.to_h['group_described_at'].to_i
    if unnamed?
      return if described_at > 1.day.ago.to_i
    else
      return unless described_at.zero? && creation_unknown?
    end

    group_contact.merge_json_column!(:additional_attributes, merge: { 'group_described_at' => Time.current.to_i })
    Whatsapp::Groups::DescribeJob.perform_later(group_contact_inbox)
  end

  def creation_unknown? = group_contact.additional_attributes.to_h['group_created_at'].blank?

  def unnamed?
    name = group_contact.name
    name.blank? || name == group_contact_inbox.source_id || name == group_contact.identifier
  end

  # Whether what this inbox delivered is filed: the group is kept, and this inbox takes part in
  # groups at all (a session inbox converted to Cloud keeps its rows and delivers nothing).
  def filed?
    return own_row_filed? if replica?

    self.class.kept?(group_contact) && self.class.handles_groups?(inbox)
  end

  # Whether the group's messages are kept: on in at least one inbox whose number is still in it and
  # whose provider handles groups, and not blocked.
  def self.kept?(group_contact)
    return false if group_contact.blocked?
    return active_rows(group_contact).any?(&:group_enabled?) if Whatsapp::Groups::Replicas.group?(group_contact)
    # A legacy group waiting for the upgrade's restore is kept where it was on: what arrives meanwhile
    # is filed in the system inbox, where the restore merges the old threads (#system_row).
    return false if Whatsapp::Groups::SystemInbox.row_for(group_contact).nil? && !awaiting_restore?(group_contact)

    active_rows(group_contact).any?(&:group_enabled?)
  end

  # The real inboxes' rows whose number is in the group and whose provider handles groups, the group
  # on there or not. The oldest membership first.
  def self.active_rows(group_contact)
    ContactInbox.joins(:inbox).where(contact_id: group_contact.id, group_left_at: nil)
                .where(inboxes: { whatsapp_groups_system: false }).includes(inbox: :channel).order(:id)
                .select { |row| handles_groups?(row.inbox) }
  end

  # The number a group is synced through, while it is kept: `inbox`'s when it names one still in
  # the group, otherwise one the group is on in, else any number still in it. Nil when there is
  # none, or `inbox` is not in the group.
  def self.sync_row(group_contact, inbox = nil)
    return unless kept?(group_contact)

    rows = active_rows(group_contact)
    return rows.find { |row| row.inbox_id == inbox.id } if inbox

    rows.find(&:group_enabled?) || rows.first
  end

  # Whether an inbox's provider takes part in WhatsApp groups at all. The provider's own
  # capability, not the kill switch: with groups off nothing is filed anyway.
  def self.handles_groups?(inbox)
    channel = inbox&.channel
    return false unless channel.is_a?(Channel::Whatsapp)
    return true if channel.provider == 'baileys'

    descriptor = channel.session_provider? && Whatsapp::Session::Registry.descriptor(channel.provider)
    descriptor.present? && descriptor.capabilities.include?('groups')
  end

  # Whether something the group sent at `time` was sent while it was kept. The group's row in the
  # system inbox records since when (`group_filed_since`, moved forward each time the group starts
  # being kept again, Whatsapp::Groups::SystemInbox.resume_filing!): anything older was sent while
  # nothing kept it, whether a history import brings it or a live delivery that was queued or
  # replayed. Kept on the row rather than on the contact, whose attributes any agent can edit.
  def admits_history_at?(time)
    since = replica? ? group_contact_inbox.group_filed_since : system_row&.group_filed_since
    # By the second, which is all a WhatsApp timestamp carries.
    since.nil? || time.nil? || time.to_i >= since.to_i
  end

  # Serializes everything filed for the group, whichever member delivered it, under the group's one
  # lock (Whatsapp::Groups::SystemInbox.under_group_lock), which turning the group on or off takes
  # too: the decision is read again once it is held, so a delivery that waited on the group going
  # off everywhere files nothing. Yields nothing, and returns nil, when the group stopped being
  # kept, or when what is being filed was sent (`sent_at`) before it was kept again.
  def with_lock(sent_at: nil, ttl: Whatsapp::Session::Inbound::Locks::CHAT_LOCK_TTL, &)
    return unless filed? && admits_history_at?(sent_at)
    return with_replica_lock(sent_at: sent_at, ttl: ttl, &) if replica?

    Whatsapp::Groups::SystemInbox.under_group_lock(group_contact, ttl: ttl) do
      refresh!
      next unless filed? && admits_history_at?(sent_at)

      yield
    end
  end

  def refresh!
    group_contact_inbox.reload if group_contact_inbox.persisted?
    group_contact.reload
    remove_instance_variable(:@system_row) if defined?(@system_row)
  end

  def system_row
    return @system_row if defined?(@system_row)

    @system_row = Whatsapp::Groups::SystemInbox.row_for(group_contact) ||
                  (Whatsapp::Groups::SystemInbox.row_for!(group_contact) if self.class.awaiting_restore?(group_contact))
  end

  def self.awaiting_restore?(group_contact)
    Whatsapp::Groups::Replicas.standing(group_contact) == :awaiting_restore
  end

  def system_inbox = system_row&.inbox

  # The message already filed for the group under one of these WhatsApp ids, delivered by whichever
  # member got there first.
  def stored_message(*ids)
    ids = ids.flatten.compact_blank
    return if ids.empty?
    return replica_messages.where(source_id: ids).order(:id).first if replica?
    return if system_row.nil?

    # After the account turned replicas off, a message filed before that is still in this inbox's
    # replica: it is what an edit or a revoke of it reaches, and what a late delivery of it repeats.
    group_messages.where(source_id: ids).order(:id).first || replica_messages.where(source_id: ids).order(:id).first
  end

  # A send the group's conversation reserved the id for and has not confirmed yet: the echo of an
  # agent's reply, arriving through any member before the send returned, must not be filed as
  # somebody's message. Every send names the number it left through (`sent_via_inbox_id`), so the
  # lookup reads the partial index on those (index_messages_on_sent_via_pending_source_id), never
  # the group's history, and an old row a retry reserved a fresh id on is still found.
  def reserved_message(*ids)
    ids = ids.flatten.compact_blank
    return if ids.empty?
    return replica_reserved(ids) if replica?
    return if system_row.nil?

    group_messages.where(message_type: :outgoing).where.not(sent_via_inbox_id: nil)
                  .where("(content_attributes#>>'{}')::jsonb->>'pending_source_id' IN (?)", ids).order(:id).first
  end

  def group_messages
    Message.where(account_id: group_contact.account_id, conversation_id: Conversation.where(contact_inbox_id: system_row.id).select(:id))
  end

  # The group's conversation, under the same rules as any conversation of an inbox locked to one.
  # Looked up and created under the group row's database lock, held to the end of the transaction,
  # which every path that opens it takes (ConversationBuilder too), so two of them never open two.
  def group_conversation(archived: false, occurred_at: nil)
    return replica_conversation(archived: archived, occurred_at: occurred_at) if replica?

    ContactInbox.transaction do
      system_row.lock!
      Whatsapp::Session::Inbound::ConversationFinder.new(
        inbox: system_inbox, contact: group_contact, contact_inbox: system_row, archived: archived, occurred_at: occurred_at
      ).perform
    end
  end

  # The account's inbox whose number wrote a group message, nil when a participant from outside the
  # account did. Every number of the account writes as the account: its messages are stored as sent,
  # with that number in `sent_via_inbox_id`, typed on the phone or not, never as a participant's.
  # `from_me` is a message the delivering inbox's own phone sent; otherwise the author is `sender`,
  # looked up among the inboxes that are in the group, then among the account's other numbers by
  # phone: a number whose session has not recorded the group yet still writes as the account.
  def account_author(sender, from_me:)
    return inbox if from_me
    return if sender.blank?

    member_inboxes.find { |member| Whatsapp::Session::Owner.owns?(member.channel, sender) } || unlisted_number(sender.phone_number)
  end

  # The same question about the author a stored message recorded (`external_author`, as WhatsApp
  # named them when it arrived), which a contact edited or merged since does not move.
  def recorded_author(phone:, lid:)
    return if phone.blank? && lid.blank?

    member_inboxes.find { |member| Whatsapp::Session::Owner.owns_party?(member.channel, phone: phone, lid: lid) } || unlisted_number(phone)
  end

  # Joined to the inboxes: a deleted inbox's rows outlive it until its async destroy runs.
  def member_inboxes
    @member_inboxes ||= ContactInbox.joins(:inbox).where(contact_id: group_contact.id).includes(inbox: :channel).map(&:inbox)
                                    .select { |member| member.channel.is_a?(Channel::Whatsapp) }
  end

  # By phone only, as one lookup: a LID says nothing until the number's session has seen it.
  def unlisted_number(phone)
    phones = Whatsapp::Session::PhoneMatch.variants(phone)
    return if phones.empty?

    Inbox.where(account_id: group_contact.account_id, whatsapp_groups_system: false, channel_type: 'Channel::Whatsapp')
         .where.not(id: member_inboxes.map(&:id))
         .joins('INNER JOIN channel_whatsapp ON channel_whatsapp.id = inboxes.channel_id')
         .where("REPLACE(channel_whatsapp.phone_number, '+', '') IN (?)", phones)
         .order(:id).first
  end

  # Every member reports the same group event (someone joined, the subject changed), and only one
  # writes its line in the conversation: the oldest membership whose number is still in the group.
  # An event that takes numbers of the account out (`departing`, their rows) is reported by the
  # oldest membership that stays: whichever member hears it first marks those rows left, and the
  # members that hear it later must still elect the same reporter. When no membership that stays has
  # the group on, the departure stops the group being kept: the first member to hear it writes the
  # line, and the ones after it find the group no longer kept.
  def reports_events?(departing: [])
    return true if replica?

    staying = self.class.active_rows(group_contact).reject { |row| departing.include?(row) }
    return true if departing.any? && staying.none?(&:group_enabled?)

    staying.first&.inbox_id == inbox.id
  end

  # Where a filed message's file is fetched from: the inbox that delivered it, which is connected by
  # definition, else the number it was sent through, else any number still in the group. Never the
  # system inbox, which has no number.
  def self.media_channel(message)
    found = named_media_inbox(message)
    return found.channel if found
    return message.inbox.channel unless Whatsapp::Groups::SystemInbox.system?(message.inbox)

    group_contact = message.conversation&.contact
    active_rows(group_contact).first&.inbox&.channel if group_contact
  end

  # Whether `inbox`, the one delivering a copy of the message, is the one its file is fetched
  # through. Any inbox when none is named.
  def self.fetched_through?(message, inbox)
    inbox.nil? || media_channel(message)&.inbox&.id == inbox.id
  end

  # The real inbox a message names: the one that delivered it, else the one it was sent through.
  def self.named_media_inbox(message)
    ids = [message.content_attributes.to_h[DELIVERED_BY], message.sent_via_inbox_id].compact_blank
    inboxes = Inbox.where(account_id: message.account_id, whatsapp_groups_system: false, id: ids).index_by(&:id)
    ids.lazy.map { |id| inboxes[id.to_i] }.find(&:present?)
  end
end

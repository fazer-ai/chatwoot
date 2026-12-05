# Decides what happens to something a WhatsApp group sent, as delivered by one inbox that
# is in the group. Every path a group message or group event enters by asks this before it
# creates a conversation, a message or a participant contact: the Baileys handlers, the
# session handlers and both history importers.
#
# A group is hidden until one of the account's inboxes is made its owner. Hidden, nothing is
# filed: the delivering inbox only records that it is in the group and when the group last
# spoke there, which is what lists it in the inbox's Groups tab. Once the group has an owner,
# everything is filed once, in the owner's conversation, whichever member inbox delivered it.
# A WhatsApp message id is the same for every participant, so the first delivery writes and
# the others find it already stored.
class Whatsapp::Groups::Admission
  # The owner changed between reading it and locking it, more times than worth retrying.
  class OwnerMoved < StandardError; end

  LOCK_WAIT = 5.seconds
  LOCK_ATTEMPTS = 3
  # Stamped on a message filed in the owner's conversation by another member inbox.
  DELIVERED_BY = 'group_delivered_by_inbox_id'.freeze
  # How far back a reservation of an agent's send is looked for.
  RESERVATION_WINDOW = 1.day

  attr_reader :inbox, :group_contact_inbox

  def initialize(inbox:, group_contact_inbox:)
    @inbox = inbox
    @group_contact_inbox = group_contact_inbox
  end

  def group_contact = group_contact_inbox.contact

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
  # say which group it is without the roster sync a hidden group must not run.
  def describe_unless_named
    return unless unnamed?

    described_at = group_contact.additional_attributes.to_h['group_described_at'].to_i
    return if described_at > 1.day.ago.to_i

    group_contact.merge_json_column!(:additional_attributes, merge: { 'group_described_at' => Time.current.to_i })
    Whatsapp::Groups::DescribeJob.perform_later(group_contact_inbox)
  end

  def unnamed?
    name = group_contact.name
    name.blank? || name == group_contact_inbox.source_id || name == group_contact.identifier
  end

  # A blocked group is hidden everywhere, whatever its owner, and so is a group whose owner's
  # number has left it: that inbox can no longer reply there, and an administrator picks
  # another one.
  #
  # And one whose owner's provider no longer handles groups: a session inbox converted to
  # Cloud keeps its rows, and a thread there could not reply to the group.
  def filed?
    owner.present? && !owner.group_left? && !group_contact.blocked? && self.class.handles_groups?(owner.inbox)
  end

  # The owner's row for a group contact, when the group is filed at all.
  def self.filing_owner(group_contact)
    return if group_contact.blocked?

    owner = ContactInbox.where(contact_id: group_contact.id).group_owner.first
    owner unless owner.nil? || owner.group_left? || !handles_groups?(owner.inbox)
  end

  # Whether a conversation can still send to its group. A thread left in a previous owner
  # (Whatsapp::Groups::OwnerChange) or in a hidden group cannot: the group is answered from
  # its owner's conversation, and a reply from another number would split it again. Only
  # while groups are on; with them off every group thread works as before.
  #
  # Decided by the contact, which is what the provider addresses: a thread opened through the
  # API for a group contact is not marked as a group thread.
  def self.replies_through?(conversation)
    return true unless conversation.contact&.group_type_group? && Whatsapp::Session::Registry.groups_enabled?
    return true unless conversation.inbox.channel.is_a?(Channel::Whatsapp)

    owner = filing_owner(conversation.contact) || Whatsapp::Groups::OwnerBackfill.candidate(conversation.contact)
    owner&.id == conversation.contact_inbox_id
  end

  # Whether an inbox's provider takes part in WhatsApp groups at all. The provider's own
  # capability, not the kill switch: with groups off nothing is filed anyway, and an owner
  # chosen while they are off has to still count once they are turned back on.
  def self.handles_groups?(inbox)
    channel = inbox&.channel
    return false unless channel.is_a?(Channel::Whatsapp)
    return true if channel.provider == 'baileys'

    descriptor = channel.session_provider? && Whatsapp::Session::Registry.descriptor(channel.provider)
    descriptor.present? && descriptor.capabilities.include?('groups')
  end

  # Whether something the group sent at `time` was sent while it was filed. The owner's row
  # records since when (`group_filed_since`, set when a hidden group gets an owner and carried
  # along when the ownership moves): anything older was sent while the group was hidden and
  # is not kept, whether a history import brings it or a live delivery that was queued or
  # replayed. Nil for a group owned before the boundary existed. Kept on the row rather than
  # on the contact, whose attributes any agent can edit.
  def admits_history_at?(time)
    since = owner&.group_filed_since
    # By the second, which is all a WhatsApp timestamp carries.
    since.nil? || time.nil? || time.to_i >= since.to_i
  end

  # A message a previous owner already filed in a thread a change of owner closed
  # (Whatsapp::Groups::OwnerChange), delivered again after the change: it stays where it is.
  # A change keeps the group's boundary, so without this a late redelivery would be filed a
  # second time in the new owner.
  def filed_in_retired_thread?(*ids)
    retired_messages(ids)&.exists? || false
  end

  # Which of these ids a closed thread already holds, in one query for a whole history run.
  def retired_source_ids(ids)
    retired_messages(ids)&.reorder(nil)&.distinct&.pluck(:source_id) || []
  end

  def retired_messages(ids)
    ids = Array(ids).flatten.compact_blank
    return if ids.empty? || owner.nil?

    retired = Conversation.where(contact_id: group_contact.id).where.not(contact_inbox_id: owner.id)
    Message.where(account_id: group_contact.account_id, conversation_id: retired.select(:id), source_id: ids)
  end

  # Filed, and in another inbox than the one that delivered it.
  def relayed?
    filed? && owner.inbox_id != inbox.id
  end

  def owner
    return @owner if defined?(@owner)

    @owner = group_contact_inbox.group_owner? ? group_contact_inbox : group_contact_inbox.group_owner_elsewhere || adopted_owner
  end

  # A group with no owner and an open thread adopts one, by the deploy backfill's rule
  # (Whatsapp::Groups::OwnerBackfill.adopt).
  def adopted_owner
    adopted = Whatsapp::Groups::OwnerBackfill.adopt(group_contact)
    return if adopted.nil?

    adopted.id == group_contact_inbox.id ? group_contact_inbox.reload : adopted
  end

  def owner_inbox = owner&.inbox

  # Serializes everything filed for the group in its owner, under the keys the owner's own
  # path takes for the same chat: the Baileys layer locks the group JID and the session layer
  # the bare group id, so a delivery through another member and one through the owner itself
  # never write the same message twice. Changing the owner and hiding the group take the
  # same keys (self.with_owner_lock), so the decision is read again once they are held: a
  # delivery that waited on an owner change files into the new owner, and one that waited
  # on a hide files nothing. Yields nothing, and returns nil, when the group stopped being
  # filed, or when what is being filed was sent (`sent_at`) before the group was filed again.
  # When this inbox became the owner meanwhile, its own chat lock is already held.
  def with_lock(sent_at: nil, &)
    LOCK_ATTEMPTS.times do
      return unless filed? && admits_history_at?(sent_at)
      return yield if owner.inbox_id == inbox.id

      outcome = locked_decision(owner, sent_at, &)
      return outcome.last if outcome.is_a?(Array)
      return if outcome == :sent_while_hidden
    end
    nil
  end

  # The decision read again under the lock of the owner it was made for.
  def locked_decision(expected, sent_at)
    self.class.with_owner_lock(expected, group_contact) do
      refresh!
      next :moved unless filed? && owner.id == expected.id
      next :sent_while_hidden unless admits_history_at?(sent_at)

      [:filed, yield]
    end
  end

  # Runs the block with the group's current owner row (nil when it has none) while that
  # owner's chat lock is held, for the changes to who owns a group: they take the same lock a
  # delivery into the owner holds. An owner that changed between the read and the lock is
  # read again under the new owner's lock. A block that finds the owner moved under the
  # contact row lock raises OwnerMoved to ask for the same.
  def self.under_current_owner(group_contact)
    LOCK_ATTEMPTS.times do
      expected = ContactInbox.where(contact_id: group_contact.id).group_owner.first
      outcome = locked_owner(expected, group_contact) { |current| [:current, yield(current)] }
      return outcome.last if outcome.is_a?(Array)
    rescue OwnerMoved
      next
    end
    raise OwnerMoved, "the owner of contact ##{group_contact.id} kept changing"
  end

  def self.locked_owner(expected, group_contact)
    return yield(nil) if expected.nil?

    with_owner_lock(expected, group_contact) do
      current = ContactInbox.where(contact_id: group_contact.id).group_owner.first
      next :moved unless current&.id == expected.id

      yield(current)
    end
  end

  # `ttl` is the lease: a roster sync holds it for as long as applying a large group takes.
  def self.with_owner_lock(owner, group_contact, ttl: Whatsapp::Session::Inbound::Locks::CHAT_LOCK_TTL, &)
    Whatsapp::Session::Inbound::Locks.with_chat_lock(owner.inbox, group_contact.identifier, owner.source_id, wait: LOCK_WAIT, ttl: ttl, &)
  end

  # Raised under the contact row lock when the owner is not the one the caller locked.
  def self.ensure_owner!(group_contact, expected)
    current = ContactInbox.where(contact_id: group_contact.id).group_owner.first
    raise OwnerMoved unless current&.id == expected&.id
  end

  def refresh!
    group_contact_inbox.reload
    group_contact.reload
    remove_instance_variable(:@owner) if defined?(@owner)
  end

  # The message already filed for the group in the owner's threads under one of these
  # WhatsApp ids, delivered by whichever member got there first. Only the owner's threads:
  # the backfill leaves retired copies of the same history in other inboxes, and an edit or
  # a reaction must land on the copy agents work in.
  def stored_message(*ids)
    ids = ids.flatten.compact_blank
    return if ids.empty?

    owner_messages.where(source_id: ids).order(:id).first
  end

  # A send the owner reserved the id for and has not confirmed yet: the echo of an agent's
  # reply, arriving through another member before the send returned, must not be filed as
  # somebody's message. Only the owner's own recent sends can hold one, which keeps the
  # lookup off the group's history.
  #
  # `sent_as_only` is for a participant's message on the owner: it can only be the echo of a reply
  # sent as that member (Whatsapp::Groups::SendAs), even one that left the group since. Those are few and
  # indexed (index_messages_on_sent_via_conversation), so their lookup needs no window, and an
  # old row a retry reserved a fresh id on is still found.
  def reserved_message(*ids, sent_as_only: false)
    ids = ids.flatten.compact_blank
    return if ids.empty?

    scope = owner_messages.where(message_type: :outgoing)
    scope = sent_as_only ? scope.where.not(sent_via_inbox_id: nil) : scope.where(created_at: RESERVATION_WINDOW.ago..)
    scope.where("(content_attributes#>>'{}')::jsonb->>'pending_source_id' IN (?)", ids).order(:id).first
  end

  def owner_messages
    Message.where(account_id: group_contact.account_id, conversation_id: Conversation.where(contact_inbox_id: owner.id).select(:id))
  end

  # The owner's thread for the group, under the same reopen rules as any conversation.
  def owner_conversation(archived: false, occurred_at: nil)
    Whatsapp::Session::Inbound::ConversationFinder.new(
      inbox: owner_inbox, contact: group_contact, contact_inbox: owner, archived: archived, occurred_at: occurred_at
    ).perform
  end

  # What the owner's own number wrote is, from the owner's side, a message it sent.
  def owner_authored?(contact)
    contact.present? && Whatsapp::Session::Owner.owns?(owner_inbox.channel, contact)
  end

  # The contact of the delivering inbox's own number, for a message that inbox's phone sent:
  # from the owner's side it is a participant like any other.
  def delivering_number_contact
    channel = inbox.channel
    existing = Whatsapp::Session::Owner.group_member(channel, group_contact)&.contact
    return existing if existing

    phone = Whatsapp::Session::PhoneMatch.digits(channel.phone_number).presence
    lid = channel.try(:provider_connection).to_h['lid'].presence
    return if phone.nil? && lid.nil?

    ::ContactInboxWithContactBuilder.new(source_id: lid || phone, inbox: inbox, contact_attributes: number_attributes(phone, lid))
                                    .perform.contact
  end

  def number_attributes(phone, lid)
    attributes = { name: inbox.name }
    attributes[:phone_number] = "+#{phone}" if phone
    attributes[:identifier] = "#{lid}@lid" if lid
    attributes
  end

  # Where a relayed message's file is fetched from: the inbox that delivered it, which is
  # connected by definition, while the owner may not be.
  def self.media_channel(message)
    delivered_by = message.content_attributes.to_h[DELIVERED_BY]
    delivering_inbox = Inbox.find_by(id: delivered_by, account_id: message.account_id) if delivered_by.present?
    (delivering_inbox || message.inbox).channel
  end
end

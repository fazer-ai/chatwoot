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
  LOCK_WAIT = 5.seconds
  LOCK_ATTEMPTS = 3
  # Stamped on a message filed in the owner's conversation by another member inbox.
  DELIVERED_BY = 'group_delivered_by_inbox_id'.freeze
  # On the group contact: when an inbox was last made the owner of a hidden group.
  FILED_SINCE = 'group_filed_since'.freeze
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
  def filed?
    owner.present? && !owner.group_left? && !group_contact.blocked?
  end

  # The owner's row for a group contact, when the group is filed at all.
  def self.filing_owner(group_contact)
    return if group_contact.blocked?

    owner = ContactInbox.where(contact_id: group_contact.id).group_owner.first
    owner unless owner.nil? || owner.group_left?
  end

  # Since when the group has been filed, when an inbox was made its owner after it had been
  # hidden. History older than that was sent while the group was hidden and is not kept,
  # whichever import brings it later. Nil for a group owned before this boundary existed.
  def admits_history_at?(time)
    since = group_contact.additional_attributes.to_h[FILED_SINCE]
    since.blank? || time.nil? || time.to_i >= since.to_i
  end

  # Filed, and in another inbox than the one that delivered it.
  def relayed?
    filed? && owner.inbox_id != inbox.id
  end

  def owner
    return @owner if defined?(@owner)

    @owner = group_contact_inbox.group_owner? ? group_contact_inbox : group_contact_inbox.group_owner_elsewhere
  end

  def owner_inbox = owner&.inbox

  # Serializes everything filed for the group in its owner, under the keys the owner's own
  # path takes for the same chat: the Baileys layer locks the group JID and the session layer
  # the bare group id, so a delivery through another member and one through the owner itself
  # never write the same message twice. Changing the owner and hiding the group take the
  # same keys (self.with_owner_lock), so the decision is read again once they are held: a
  # delivery that waited on an owner change files into the new owner, and one that waited
  # on a hide files nothing. Yields nothing, and returns nil, when the group stopped being
  # filed. When this inbox became the owner meanwhile, its own chat lock is already held.
  def with_lock
    LOCK_ATTEMPTS.times do
      return unless filed?
      return yield if owner.inbox_id == inbox.id

      expected = owner
      outcome = self.class.with_owner_lock(expected, group_contact) do
        refresh!
        next :moved unless filed? && owner.id == expected.id

        [:filed, yield]
      end
      return outcome.last if outcome.is_a?(Array)
    end
    nil
  end

  def self.with_owner_lock(owner, group_contact, &)
    Whatsapp::Session::Inbound::Locks.with_chat_lock(owner.inbox, group_contact.identifier, owner.source_id, wait: LOCK_WAIT, &)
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
  def reserved_message(*ids)
    ids = ids.flatten.compact_blank
    return if ids.empty?

    owner_messages.where(message_type: :outgoing, created_at: RESERVATION_WINDOW.ago..)
                  .where("(content_attributes#>>'{}')::jsonb->>'pending_source_id' IN (?)", ids)
                  .order(:id).first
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

# Turns a WhatsApp group on in one inbox: agents of that inbox see the group's conversation from
# now on (GroupAudience), and nothing changes in the other inboxes it is on in.
#
# The conversation lives in one of the inboxes the group is on in, its owner, and everything the
# group sends is filed there once, whichever member inbox delivered it
# (Whatsapp::Groups::Admission). When the group was off everywhere, this inbox becomes the owner:
# the group's conversation, if it had one, moves here and is resumed (Whatsapp::Groups::Move),
# and what the group sent while it was off is not kept. A group that never had a conversation is
# synced once, since a group that is off is never given its roster.
class Whatsapp::Groups::Enable
  class NotAGroup < StandardError; end
  # The inbox's number is no longer in the group, or its provider does not handle groups.
  class NotAMember < StandardError; end

  attr_reader :contact_inbox

  # `contact_inbox` is the group contact's row in the inbox the group is turned on in.
  # `filed_since`, when given, is where the group's boundary starts if this makes it filed again:
  # an inbox showing new groups on its own keeps the message that showed it (Whatsapp::Groups::AutoShow),
  # and syncs the roster `sync_wait` later, after that message opened the conversation.
  def initialize(contact_inbox:, filed_since: nil, sync_wait: nil)
    @contact_inbox = contact_inbox
    @filed_since = filed_since
    @sync_wait = sync_wait
  end

  # True when the group started being filed here, as its owner.
  def perform
    raise NotAGroup, "contact ##{group_contact.id} is not a group" unless group_contact.group_type_group?
    # A session inbox converted to Cloud keeps its rows, and could neither receive the group nor
    # reply there: refused like a non-member.
    raise NotAMember, "inbox ##{inbox.id} does not handle groups" unless Whatsapp::Groups::Admission.handles_groups?(inbox)

    outcome = Whatsapp::Groups::Disable.quietly(announce: true) do
      Whatsapp::Groups::Admission.under_current_owner(group_contact) { |owner| enable(owner) }
    end
    return false if outcome == :unchanged

    Whatsapp::Groups::AudienceChange.new(group_contact: group_contact, moves: outcome.is_a?(Array) ? outcome : []).perform
    return false unless outcome.is_a?(Array)

    sync_roster
    true
  end

  private

  def group_contact = contact_inbox.contact
  def inbox = contact_inbox.inbox

  # Called with the owner's chat lock held, which its deliveries hold while they file
  # (Admission#with_lock). Membership is checked here too, under the lock.
  def enable(owner)
    group_contact.with_lock do
      # The row is locked with the role change, so a leave reported for it either lands before
      # this check or after the change, never in between.
      contact_inbox.lock!
      raise NotAMember, "inbox ##{inbox.id} has left the group" if contact_inbox.group_left?

      Whatsapp::Groups::Admission.ensure_owner!(group_contact, owner)
      # Already on here still takes the conversation over when the owner can no longer keep it.
      next take_over(owner) unless filing?(owner)
      next :unchanged if contact_inbox.group_enabled?

      contact_inbox.update!(group_role: :shown)
      :shown
    end
  end

  # An owner whose number left the group, or whose inbox no longer handles groups, keeps the group
  # on there but no longer keeps the conversation.
  def take_over(owner)
    owner&.update!(group_role: :shown) unless owner&.id == contact_inbox.id
    contact_inbox.update!(group_role: :owner, group_filed_since: @filed_since || Time.current)
    Whatsapp::Groups::Move.new(group_contact: group_contact, destination: contact_inbox).perform
  end

  def filing?(owner)
    owner.present? && !owner.group_left? && Whatsapp::Groups::Admission.handles_groups?(owner.inbox)
  end

  def sync_roster
    return unless Whatsapp::Session::Registry.groups_enabled?
    return if group_contact.additional_attributes&.dig('group_last_synced_at').present?

    job = @sync_wait ? Contacts::SyncGroupJob.set(wait: @sync_wait) : Contacts::SyncGroupJob
    job.perform_later(group_contact, channel: inbox.channel, reroute: true)
  end
end

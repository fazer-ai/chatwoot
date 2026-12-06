# Turns a WhatsApp group on in one inbox: agents of that inbox see the group's conversation from
# now on (GroupAudience), and the other inboxes do not change. The conversation stays where it is,
# in the account's system inbox (Whatsapp::Groups::SystemInbox), created with the first group
# turned on. When no number kept the group before, what the group sent meanwhile is not kept, and a
# group never synced is synced once, since a group that is off is never given its roster.
class Whatsapp::Groups::Enable
  class NotAGroup < StandardError; end
  # The inbox's number is no longer in the group, or its provider does not handle groups.
  class NotAMember < StandardError; end

  attr_reader :contact_inbox

  # `contact_inbox` is the group contact's row in the inbox the group is turned on in.
  # `filed_since`, when given, is where the group's boundary starts if this makes it kept again:
  # an inbox showing new groups on its own keeps the message that showed it (Whatsapp::Groups::AutoShow),
  # and syncs the roster `sync_wait` later, after that message opened the conversation.
  def initialize(contact_inbox:, filed_since: nil, sync_wait: nil)
    @contact_inbox = contact_inbox
    @filed_since = filed_since
    @sync_wait = sync_wait
  end

  # True when the group was turned on here.
  def perform
    raise NotAGroup, "contact ##{group_contact.id} is not a group" unless group_contact.group_type_group?
    # A session inbox converted to Cloud keeps its rows, and could neither receive the group nor
    # reply there: refused like a non-member.
    raise NotAMember, "inbox ##{inbox.id} does not handle groups" unless Whatsapp::Groups::Admission.handles_groups?(inbox)

    Whatsapp::Groups::SystemInbox.row_for!(group_contact)
    changed = Whatsapp::Groups::SystemInbox.under_group_lock(group_contact) { enable }
    return false unless changed

    Whatsapp::Groups::AudienceChange.new(group_contact: group_contact).perform
    sync_roster
    true
  end

  private

  def group_contact = contact_inbox.contact
  def inbox = contact_inbox.inbox

  # Under the group's lock, which every delivery holds while it files (Admission#with_lock).
  def enable
    contact_inbox.reload
    raise NotAMember, "inbox ##{inbox.id} has left the group" if contact_inbox.group_left?
    return false if contact_inbox.group_enabled?

    Whatsapp::Groups::SystemInbox.resume_filing!(group_contact, since: @filed_since || Time.current) do
      contact_inbox.update!(group_enabled: true)
    end
    true
  end

  def sync_roster
    return unless Whatsapp::Session::Registry.groups_enabled?
    return if group_contact.additional_attributes&.dig('group_last_synced_at').present?

    job = @sync_wait ? Contacts::SyncGroupJob.set(wait: @sync_wait) : Contacts::SyncGroupJob
    job.perform_later(group_contact, channel: inbox.channel, reroute: true)
  end
end

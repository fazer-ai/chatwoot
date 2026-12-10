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
  # unless the group was turned off by hand after it (#since), and syncs the roster `sync_wait` later, after that message opened the conversation.
  # `contact_id`, when given, is the group the membership must still belong to when the switch is
  # written: a membership a contact merge moved meanwhile is left alone.
  def initialize(contact_inbox:, filed_since: nil, sync_wait: nil, contact_id: nil)
    @contact_inbox = contact_inbox
    @contact_id = contact_id
    @filed_since = filed_since
    @sync_wait = sync_wait
  end

  # True when the group was turned on here.
  def perform
    raise NotAGroup, "contact ##{group_contact.id} is not a group" unless group_contact.group_type_group?
    # A session inbox converted to Cloud keeps its rows, and could neither receive the group nor
    # reply there: refused like a non-member.
    raise NotAMember, "inbox ##{inbox.id} does not handle groups" unless Whatsapp::Groups::Admission.handles_groups?(inbox)

    Whatsapp::Groups::SystemInbox.row_for!(group_contact) unless replica?
    changed = Whatsapp::Groups::SystemInbox.under_group_lock(group_contact) { enable }
    return false unless changed

    Whatsapp::Groups::AudienceChange.new(group_contact: group_contact).perform
    sync_roster
    true
  end

  private

  def group_contact = @group_contact ||= contact_inbox.contact
  def inbox = contact_inbox.inbox

  # Under the group's lock, which every delivery holds while it files (Admission#with_lock), and the
  # row's, which a contact merge waits on.
  def enable
    ContactInbox.transaction do
      contact_inbox.lock!
      raise NotAMember, "inbox ##{inbox.id} has left the group" if contact_inbox.group_left?

      if contact_inbox.group_enabled? || (@contact_id && contact_inbox.contact_id != @contact_id)
        false
      elsif replica?
        enable_replica
      else
        Whatsapp::Groups::SystemInbox.resume_filing!(group_contact, since: since) do
          contact_inbox.update!(group_enabled: true)
        end
        true
      end
    end
  end

  # A group filed in replicas (Whatsapp::Groups::Replicas) keeps its boundary on this inbox's own row:
  # this replica files what the group sends from now on, never what it sent while it was off here.
  def enable_replica
    contact_inbox.update!(group_enabled: true)
    Whatsapp::Groups::SystemInbox.move_boundary!(contact_inbox, since)
    true
  end

  def replica?
    return @replica if defined?(@replica)

    @replica = Whatsapp::Groups::Replicas.group?(group_contact)
  end

  # Never before the last time an administrator turned the group off by hand in any inbox
  # (Whatsapp::Groups::Disable stamps `group_hidden_at`): a boundary from before it, a gap the inbox
  # is importing or a live message replayed late, is from now, so what the group sent while it was
  # off is not kept. Read under the group's lock, after any disable that held it.
  def since
    since = @filed_since || Time.current
    # A replica answers only for its own inbox: another inbox turning the group off says nothing
    # about what this one files.
    rows = replica? ? ContactInbox.where(id: contact_inbox.id) : ContactInbox.where(contact_id: group_contact.id)
    turned_off = rows.maximum(:group_hidden_at)
    turned_off && since < turned_off ? Time.current : since
  end

  def sync_roster
    return unless Whatsapp::Session::Registry.groups_enabled?
    return if group_contact.additional_attributes&.dig('group_last_synced_at').present?

    job = @sync_wait ? Contacts::SyncGroupJob.set(wait: @sync_wait) : Contacts::SyncGroupJob
    job.perform_later(group_contact, channel: inbox.channel, reroute: true)
  end
end

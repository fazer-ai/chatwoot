# A message from a group an inbox lists for the first time, delivered while the inbox is set to
# show new groups on its own (Inbox#whatsapp_groups_auto_show), turns the group on in that inbox
# (Whatsapp::Groups::Enable). Only when the inbox started listing the group after the option was
# turned on: a group it already listed then, or one an administrator turned off here, stays as it
# was. A group arriving through several such inboxes is turned on in each of them.
#
# The boundary, when this makes the group kept again, is the earliest of the message's own time and
# the boundary of the gap the inbox is importing after a reconnect
# (Whatsapp::Session::Inbound::Coverage.gap_boundary): the message that showed the group is kept,
# and so is what the group sent while the inbox was offline, whether the live message or the import
# runs first. Never before a boundary the group already had (Whatsapp::Groups::SystemInbox.resume_filing!).
class Whatsapp::Groups::AutoShow
  # How long the roster sync waits, so it runs after the message opened the conversation.
  SYNC_DELAY = 5.seconds

  def initialize(admission)
    @inbox = admission.inbox
    @row = admission.group_contact_inbox
    @group_contact = admission.group_contact
  end

  # True when this turned the group on in this inbox.
  def perform(sent_at: nil)
    return false unless expected?

    Whatsapp::Groups::Enable.new(contact_inbox: @row, filed_since: filed_since(sent_at), sync_wait: SYNC_DELAY).perform
  rescue Whatsapp::Groups::Enable::NotAMember
    false
  end

  # Whether a message delivered now turns the group on here. Asked by the media prefetch too,
  # which downloads before the lock for a group this message is about to show. A row not saved
  # yet is the first delivery of a group the inbox never listed.
  def expected?
    return false unless listed_since_option?
    return false if @row.group_enabled? || @row.group_left?

    !@group_contact.blocked? && Whatsapp::Groups::Admission.handles_groups?(@inbox)
  end

  private

  def filed_since(sent_at)
    [sent_at, Whatsapp::Session::Inbound::Coverage.gap_boundary(@inbox), Time.current].compact.min
  end

  # Listed after the option was turned on, and never turned off here by hand since
  # (Whatsapp::Groups::Disable stamps `group_hidden_at`): that choice is kept.
  def listed_since_option?
    since = @inbox.whatsapp_groups_auto_show_since
    return false if since.blank?

    @row.new_record? || (@row.created_at >= since && @row.group_hidden_at.nil?)
  end
end

# A message from a group an inbox lists for the first time, delivered while the inbox is set to
# show new groups on its own (Inbox#whatsapp_groups_auto_show), makes the inbox the group's owner,
# so the message is filed in a conversation there (Whatsapp::Groups::Admission). Only for a group
# no inbox shows and no administrator hid, and only when the inbox started listing it after the
# option was turned on: a group it already listed then stays as it was.
#
# Under the group contact's row lock, which every change of owner takes, and read again there:
# the first of two inboxes delivering the same new group at once owns it, and the other one's
# copy is filed there. The boundary is the message's own time, so the message that showed the
# group is kept while what the group sent before it, which an import may bring later, is not.
class Whatsapp::Groups::AutoShow
  # How long the roster sync waits, so it runs after the message opened the conversation.
  SYNC_DELAY = 5.seconds

  def initialize(admission)
    @inbox = admission.inbox
    @row = admission.group_contact_inbox
    @group_contact = admission.group_contact
  end

  # True when the group was shown here.
  def perform(sent_at: nil)
    return false unless new_here?

    shown = @group_contact.with_lock do
      @row.reload
      next false unless new_here? && !ContactInbox.where(contact_id: @group_contact.id).group_owner.exists?

      @row.update!(group_role: :owner, group_filed_since: [sent_at, Time.current].compact.min)
    end
    sync_roster if shown
    shown
  end

  private

  def new_here?
    since = @inbox.whatsapp_groups_auto_show_since
    return false if since.nil? || @row.created_at < since
    return false if @row.group_owner? || @row.group_hidden_at.present? || @row.group_left?

    !@group_contact.blocked? && Whatsapp::Groups::Admission.handles_groups?(@inbox)
  end

  # A group that was hidden was never given its roster (Whatsapp::Groups::OwnerChange#sync_roster).
  def sync_roster
    return if @group_contact.additional_attributes&.dig('group_last_synced_at').present?

    Contacts::SyncGroupJob.set(wait: SYNC_DELAY).perform_later(@group_contact, channel: @inbox.channel, reroute: true)
  end
end

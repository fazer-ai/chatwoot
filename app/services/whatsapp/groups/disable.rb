# Turns a WhatsApp group off in one inbox: agents who see it only through that inbox stop seeing
# it (GroupAudience), and nothing changes in the other inboxes it is on in. Nothing is resolved.
#
# When the inbox kept the group's conversation (its owner) and the group is still on in another
# inbox, the same conversation moves there (Whatsapp::Groups::Move). When it was the last inbox
# the group was on in, the conversation stays where it is, visible to whoever accesses that inbox,
# with the composer replaced by a notice, and nothing the group sends is kept until it is turned
# on again (Whatsapp::Groups::Admission).
class Whatsapp::Groups::Disable
  attr_reader :contact_inbox

  # `contact_inbox` is the group contact's row in the inbox the group is turned off in.
  def initialize(contact_inbox:)
    @contact_inbox = contact_inbox
  end

  def perform
    run(turned_off: -> { @turned_off ? [contact_inbox.inbox_id] : [] }) { |owner| disable_here(owner) }
    contact_inbox
  end

  # Turns the group off in every inbox at once. The conversation stays in the inbox that kept it.
  def self.everywhere(group_contact)
    turned_off = []
    new(contact_inbox: nil).send(:run, group_contact, turned_off: -> { turned_off }) do
      rows = ContactInbox.where(contact_id: group_contact.id).group_enabled.to_a
      turned_off = rows.map(&:inbox_id)
      rows.each { |row| row.update!(group_role: :hidden, group_hidden_at: Time.current) }
      release_unseen_assignees(group_contact)
    end
  end

  # When the conversation stays where it is, an assignee who saw it only through an inbox it was
  # just turned off in can no longer open it, and it is left unassigned, as a move does
  # (Whatsapp::Groups::Move). Asked of the conversation policy, which knows teams and custom roles.
  # Returns the changes, for Whatsapp::Groups::AudienceChange.
  def self.release_unseen_assignees(group_contact)
    group_contact.conversations.group_type_group.where.not(assignee_id: nil).filter_map do |conversation|
      next if sees?(conversation.assignee, conversation)

      changes = { 'assignee_id' => [conversation.assignee_id, nil] }
      conversation.update!(assignee_id: nil)
      [conversation, changes]
    end
  end

  def self.sees?(user, conversation)
    account_user = AccountUser.find_by(account_id: conversation.account_id, user_id: user.id)
    return false if account_user.nil?

    ConversationPolicy.new({ user: user, account: conversation.account, account_user: account_user }, conversation).show?
  end

  # Turning a group on or off, and the move that may come with it, is not an agent's action on the
  # conversation: an automation or a webhook must not take it for one. So the write runs as
  # Import::SilentWrite, which keeps everything aimed at the world (automations, CSAT, webhooks,
  # notifications) from running and, with `announce`, still pushes the change to open dashboards.
  def self.quietly(announce:, &)
    Import::SilentWrite.wrap(announce: announce, &)
  end

  # Hands the conversation to another inbox the group is on in when its owner can no longer keep
  # it: the owner's number left the group, or its inbox stopped handling groups. Nothing when the
  # owner still keeps it, when the group is blocked, or when no other inbox can take it.
  def self.hand_over(group_contact)
    new(contact_inbox: nil).send(:run, group_contact, turned_off: -> { [] }) do |owner|
      next [] if owner.nil? || group_contact.reload.blocked? || Whatsapp::Groups::Admission.filing_owner(group_contact).present?

      successor = successor(group_contact)
      next [] if successor.nil?

      owner.update!(group_role: :shown)
      # The group was never off: the boundary stays where it was, so nothing delivered or replayed
      # since is dropped.
      successor.update!(group_role: :owner, group_filed_since: owner.group_filed_since || Time.current)
      Whatsapp::Groups::Move.new(group_contact: group_contact, destination: successor).perform
    end
  end

  # The inbox the conversation moves to: one the group is on in whose number is still in the group
  # and whose provider handles groups, the oldest membership first.
  def self.successor(group_contact)
    ContactInbox.where(contact_id: group_contact.id, group_left_at: nil).group_shown.includes(inbox: :channel).order(:id)
                .find { |row| Whatsapp::Groups::Admission.handles_groups?(row.inbox) }
  end

  private

  # Under the chat lock of the group's owner, which every delivery filed into it holds
  # (Admission#with_lock): a delivery that waited on this files into the inbox the conversation
  # moved to, or nothing once the group is off everywhere.
  def run(group_contact = contact_inbox.contact, turned_off:)
    moves = self.class.quietly(announce: true) do
      Whatsapp::Groups::Admission.under_current_owner(group_contact) do |owner|
        group_contact.with_lock do
          Whatsapp::Groups::Admission.ensure_owner!(group_contact, owner)
          yield(owner)
        end
      end
    end
    Whatsapp::Groups::AudienceChange.new(group_contact: group_contact, moves: moves, turned_off: turned_off.call).perform
  end

  def disable_here(owner)
    contact_inbox.reload
    return [] unless contact_inbox.group_enabled?

    # Stamped so an inbox showing new groups on its own does not turn it back on (Whatsapp::Groups::AutoShow).
    contact_inbox.update!(group_role: :hidden, group_hidden_at: Time.current)
    @turned_off = true
    group_contact = contact_inbox.contact
    successor = self.class.successor(group_contact) if owner&.id == contact_inbox.id
    return self.class.release_unseen_assignees(group_contact) if successor.nil?

    successor.update!(group_role: :owner, group_filed_since: owner.group_filed_since || Time.current)
    Whatsapp::Groups::Move.new(group_contact: group_contact, destination: successor).perform
  end
end

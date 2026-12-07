# Turns a WhatsApp group off in one inbox: agents who see it only through that inbox stop seeing it
# (GroupAudience), and the other inboxes do not change. Nothing is resolved and the conversation
# stays where it is, in the account's system inbox. Off in the last inbox, the conversation is seen
# by administrators only, with the composer replaced by a notice, and nothing the group sends is
# kept until it is turned on again (Whatsapp::Groups::Admission.kept?).
class Whatsapp::Groups::Disable
  attr_reader :contact_inbox

  # `contact_inbox` is the group contact's row in the inbox the group is turned off in.
  def initialize(contact_inbox:)
    @contact_inbox = contact_inbox
  end

  def perform
    turned_off = self.class.run(contact_inbox.contact) do
      contact_inbox.reload
      next [] unless contact_inbox.group_enabled?

      # Stamped so an inbox showing new groups on its own does not turn it back on (Whatsapp::Groups::AutoShow).
      contact_inbox.update!(group_enabled: false, group_hidden_at: Time.current)
      self.class.stamp_turned_off(contact_inbox.contact)
      [contact_inbox.inbox_id]
    end
    Whatsapp::Groups::AudienceChange.new(group_contact: contact_inbox.contact, turned_off: turned_off).perform
    contact_inbox
  end

  # Turns the group off in every inbox at once.
  def self.everywhere(group_contact)
    turned_off = run(group_contact) do
      rows = ContactInbox.where(contact_id: group_contact.id).group_enabled.to_a
      rows.each { |row| row.update!(group_enabled: false, group_hidden_at: Time.current) }
      stamp_turned_off(group_contact) if rows.any?
      rows.map(&:inbox_id)
    end
    Whatsapp::Groups::AudienceChange.new(group_contact: group_contact, turned_off: turned_off).perform
  end

  # Under the group's lock, which every delivery holds while it files (Admission#with_lock): a
  # delivery that waited on the group going off everywhere files nothing. An assignee who saw the
  # conversation only through an inbox it was just turned off in is left unassigned.
  def self.run(group_contact)
    Whatsapp::Groups::SystemInbox.under_group_lock(group_contact) do
      turned_off = yield
      quietly(announce: true) { release_unseen_assignees(group_contact) } if turned_off.any?
      turned_off
    end
  end

  # Off by hand in the last inbox that kept it: the group's row in the system inbox records when, so
  # an inbox that shows it on its own later does not bring back what it sent while it was off
  # (Whatsapp::Groups::AutoShow). A number leaving the group is not turning it off by hand.
  def self.stamp_turned_off(group_contact)
    return if Whatsapp::Groups::Admission.kept?(group_contact)

    Whatsapp::Groups::SystemInbox.row_for(group_contact)&.update!(group_hidden_at: Time.current)
  end

  # Asked of the conversation policy, which knows teams and custom roles.
  def self.release_unseen_assignees(group_contact)
    group_contact.conversations.group_type_group.where.not(assignee_id: nil).find_each do |conversation|
      conversation.update!(assignee_id: nil) unless sees?(conversation.assignee, conversation)
    end
  end

  def self.sees?(user, conversation)
    account_user = AccountUser.find_by(account_id: conversation.account_id, user_id: user.id)
    return false if account_user.nil?

    ConversationPolicy.new({ user: user, account: conversation.account, account_user: account_user }, conversation).show?
  end

  # Turning a group on or off is not an agent's action on the conversation: an automation or a
  # webhook must not take the assignee it releases for one. So the write runs as
  # Import::SilentWrite, which keeps everything aimed at the world (automations, CSAT, webhooks,
  # notifications) from running and, with `announce`, still pushes the change to open dashboards.
  def self.quietly(announce:, &)
    Import::SilentWrite.wrap(announce: announce, &)
  end
end

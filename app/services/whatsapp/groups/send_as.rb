# Sending in a group's conversation through another of the account's numbers that is in the
# group (#1027). The conversation lives in the group's owner (Whatsapp::Groups::Admission); a
# member inbox with the `reply` role can also send there, and the message stays in the
# owner's conversation, recording the inbox it went out through in `sent_via_inbox_id`.
#
# That column is written only here, from a request the server checked, never from the client:
# it decides which number the message leaves through, so a client able to set it could send
# through any inbox of the account.
class Whatsapp::Groups::SendAs
  class NotAllowed < StandardError; end

  # The attributes a new message takes for the inbox the sender picked. Nothing for no pick,
  # for the conversation's own inbox, and for anything that is not an outgoing public reply.
  def self.attributes_for(user:, conversation:, inbox_id:, outgoing:)
    return {} if inbox_id.blank? || !outgoing
    return {} if inbox_id.to_i == conversation.inbox_id

    { sent_via_inbox_id: new(user: user, conversation: conversation, inbox_id: inbox_id).checked_inbox.id }
  end

  # The inbox a message leaves through: the one it was sent as, or its own.
  def self.sending_inbox(message)
    return message.inbox if message.sent_via_inbox_id.blank?

    Inbox.find_by(id: message.sent_via_inbox_id, account_id: message.account_id)
  end

  # Whether the inbox a message was sent as can still send it: read again at send time, since
  # the role may have changed, or the number left the group, while the send was queued.
  def self.still_allowed?(message)
    return true if message.sent_via_inbox_id.blank?

    inbox = sending_inbox(message)
    inbox.present? && reply_membership(message.conversation.contact_id, inbox).present?
  end

  def self.reply_membership(group_contact_id, inbox)
    membership = ContactInbox.find_by(contact_id: group_contact_id, inbox_id: inbox.id)
    return unless membership&.group_reply? && membership.group_left_at.nil?
    return unless Whatsapp::Groups::Admission.handles_groups?(inbox)

    membership
  end

  def initialize(user:, conversation:, inbox_id:)
    @user = user
    @conversation = conversation
    @inbox_id = inbox_id
  end

  def checked_inbox
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') unless group_thread?

    inbox = accessible_inboxes.find_by(id: @inbox_id)
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') if inbox.nil?
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') if self.class.reply_membership(@conversation.contact_id, inbox).nil?

    inbox
  end

  private

  # Only the owner's conversation of a shown group sends at all (Admission.replies_through?).
  def group_thread?
    @conversation.contact&.group_type_group? &&
      Whatsapp::Session::Registry.groups_enabled? &&
      Whatsapp::Groups::Admission.replies_through?(@conversation)
  end

  # Sending as an inbox takes being one of its members: an administrator is one of every
  # inbox's. A bot or an API client acting with no user picks nothing. Read from the
  # conversation's account, not from Current, which a job or a nested service may have reset.
  def accessible_inboxes
    return Inbox.none unless @user.is_a?(User)

    account_user = @user.account_users.find_by(account_id: @conversation.account_id)
    return Inbox.none if account_user.nil?
    return @conversation.account.inboxes if account_user.administrator?

    @user.inboxes.where(account_id: @conversation.account_id)
  end
end

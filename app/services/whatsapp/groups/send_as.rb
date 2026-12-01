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
  # Only an omitted pick (nil or the empty string a form sends) means the conversation's own
  # number. Any other value that is not an id is refused, never read as one: `"12x".to_i` is
  # 12, and `false`, `[]` or blanks are not an omission either.
  def self.attributes_for(user:, conversation:, inbox_id:, outgoing:)
    return {} if inbox_id.nil? || inbox_id == '' || !outgoing
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') unless id_like?(inbox_id)
    return {} if inbox_id.to_i == conversation.inbox_id

    { sent_via_inbox_id: new(user: user, conversation: conversation, inbox_id: inbox_id).checked_inbox.id }
  end

  # The group a group conversation is addressed to: the id its membership (contact inbox) was
  # created under, which no contact edit changes. Nil for any other conversation.
  def self.group_id(conversation)
    return unless conversation.contact&.group_type_group?

    conversation.contact_inbox&.source_id.to_s.split('@').first.presence
  end

  # The copy of a reply's echo the owner filed as a participant's message before the send stored
  # its id: a provider that picks its own id (uazapi) gives the owner's delivery that id without
  # the reservation, so it cannot be matched until now. The same WhatsApp id in the same
  # conversation is the same message, so the copy goes and the reply stays.
  def self.retire_early_echo(message)
    return if message.sent_via_inbox_id.blank? || message.source_id.blank?

    message.conversation.messages.incoming.where(source_id: message.source_id).where.not(id: message.id).find_each(&:destroy!)
  end

  def self.id_like?(value)
    (value.is_a?(String) || value.is_a?(Integer)) && value.to_s.match?(/\A[1-9]\d*\z/)
  end

  # The inbox a message leaves through: the one it was sent as, or its own.
  def self.sending_inbox(message)
    return message.inbox if message.sent_via_inbox_id.blank?

    Inbox.find_by(id: message.sent_via_inbox_id, account_id: message.account_id)
  end

  # Whether the inbox a message was sent as can still send it: read again at send time, since
  # the role may have changed, or the number left the group, while the send was queued.
  # With groups switched off nothing more goes out through another number, queued or retried.
  def self.still_allowed?(message)
    return true if message.sent_via_inbox_id.blank?
    return false unless Whatsapp::Session::Registry.groups_enabled?

    inbox = sending_inbox(message)
    inbox.present? && reply_membership(message.conversation.contact_id, inbox).present?
  end

  def self.reply_membership(group_contact_id, inbox)
    membership = ContactInbox.find_by(contact_id: group_contact_id, inbox_id: inbox.id)
    return unless membership&.group_reply? && membership.group_left_at.nil?
    return unless Whatsapp::Groups::Admission.handles_groups?(inbox)

    membership
  end

  # A retry or an edit is a new request to act through that number, so it takes the same access
  # the first send took, checked for whoever asks. An inbox that is gone refuses too: no other
  # number can retry or edit what it sent.
  def self.check_sender!(user:, message:)
    return if message.sent_via_inbox_id.blank?

    new(user: user, conversation: message.conversation, inbox_id: message.sent_via_inbox_id).checked_inbox
  end

  # Access to the inbox the message was sent as, without asking its role. Nothing to check when
  # that inbox is gone: no revoke can go out through it.
  def self.check_access!(user:, message:)
    return if message.sent_via_inbox_id.blank?

    inbox = sending_inbox(message)
    return if inbox.nil?

    checker = new(user: user, conversation: message.conversation, inbox_id: inbox.id)
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') unless checker.accessible?(inbox)
  end

  # The channel an edit or a revoke of the message goes through: the number that sent it. Nil
  # when the inbox it was sent as is gone, since another number cannot edit or revoke it.
  def self.sending_channel(message)
    sending_inbox(message)&.channel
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

  def accessible?(inbox)
    accessible_inboxes.exists?(id: inbox.id)
  end

  private

  # Only the conversation of a shown group in its owner inbox sends as another number. Asked
  # of the owner directly: Admission.replies_through? says yes to every conversation that is
  # not a WhatsApp group thread, an API inbox's included.
  def group_thread?
    contact = @conversation.contact
    return false unless contact&.group_type_group? && Whatsapp::Session::Registry.groups_enabled?
    return false unless Whatsapp::Groups::Admission.filing_owner(contact)&.inbox_id == @conversation.inbox_id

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

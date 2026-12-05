# Sending in a group's conversation through another of the account's numbers that is in the
# group. The conversation is kept in one of the inboxes the group is on in, its owner
# (Whatsapp::Groups::Admission); a reply goes out through the number of any inbox the group is on
# in and the sender has access to, and stays in the one conversation, recording the inbox it went
# out through in `sent_via_inbox_id`. An inbox the group is off in does not send.
#
# That column is written only here, from a request the server checked, never from the client:
# it decides which number the message leaves through, so a client able to set it could send
# through any inbox of the account.
class Whatsapp::Groups::SendAs
  class NotAllowed < StandardError; end
  # A group conversation whose membership does not hold a group's JID. Its reply, edit or
  # revoke goes nowhere rather than to whatever else the contact carries.
  class UnknownGroup < StandardError; end

  # A WhatsApp group's JID: 18 digits today, `<creator's phone>-<timestamp>` for an old group.
  # Never a phone number, which is at most 15 digits.
  GROUP_ID = /\A(?:\d{16,}|\d+-\d+)\z/

  # The attributes a new message takes for the inbox the sender picked. Nothing for the
  # conversation's own inbox, and for anything that is not an outgoing public reply. An omitted
  # pick (nil or the empty string a form sends) is the sender's own number in the group
  # (default_attributes). Any other value that is not an id is refused, never read as one:
  # `"12x".to_i` is 12, and `false`, `[]` or blanks are not an omission either.
  def self.attributes_for(user:, conversation:, inbox_id:, outgoing:)
    return {} unless outgoing
    return default_attributes(user: user, conversation: conversation) if inbox_id.nil? || inbox_id == ''
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') unless id_like?(inbox_id)
    return own_number_pick(user: user, conversation: conversation) if inbox_id.to_i == conversation.inbox_id

    { sent_via_inbox_id: new(user: user, conversation: conversation, inbox_id: inbox_id).checked_inbox.id }
  end

  # With no pick, a reply in a group goes out through the conversation's own number when the
  # sender has access to it, and otherwise through the one inbox the group is on in that they
  # do: an agent who sees the group only through another inbox (GroupAudience) replies as that
  # inbox, with no picker. Nothing for a bot or an API client acting with no user, which reply
  # as the conversation's own number, and for any conversation that is not a group's.
  def self.default_attributes(user:, conversation:)
    return {} unless user.is_a?(User)

    checker = new(user: user, conversation: conversation, inbox_id: nil)
    return {} if !checker.group_thread? || checker.accessible?(conversation.inbox)

    inbox = checker.sendable_inboxes.first
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') if inbox.nil?

    { sent_via_inbox_id: inbox.id }
  end

  # Picking the conversation's own number by name takes access to it, as any other number does:
  # an agent who sees the group only through another inbox cannot send through it.
  def self.own_number_pick(user:, conversation:)
    return {} unless user.is_a?(User)

    checker = new(user: user, conversation: conversation, inbox_id: nil)
    return {} if !checker.group_thread? || checker.accessible?(conversation.inbox)

    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed')
  end

  # The group a group conversation is addressed to: the id its membership (contact inbox) was
  # created under, which no contact edit changes. Nil for any other conversation.
  #
  # A membership written by an API request before only the provider could make one
  # (ContactInboxBuilder) may hold a phone, or another group's id: raises UnknownGroup when the
  # id is not a group's, or is the one another group contact of the account is known by.
  def self.group_id(conversation)
    contact = conversation.contact
    return unless contact&.group_type_group?

    id = conversation.contact_inbox&.source_id.to_s.split('@').first
    return id if addresses_group?(contact, id)

    raise UnknownGroup, I18n.t('errors.whatsapp.group_address_unknown')
  end

  # Whether a membership of `contact` under `source_id` names the group: a group JID, and not
  # the one another group contact of the account is known by.
  def self.addresses_group?(contact, source_id)
    id = source_id.to_s.split('@').first
    return false unless id&.match?(GROUP_ID)

    !Contact.where(account_id: contact.account_id).group_type_group.where.not(id: contact.id).exists?(identifier: "#{id}@g.us")
  end

  # Raises UnknownGroup for a group conversation whose membership holds no group id, so an edit
  # or a revoke is refused before the message changes rather than failing on the provider.
  def self.ensure_group_address!(conversation)
    group_id(conversation)
  end

  # Whether an inbox can send in a group as another member: it takes part in groups, and its
  # provider sends under the id this app reserves (`echo_by_reserved_id`). That id is what the
  # owner and every other member recognise the reply's echo by. A provider that picks its own id
  # (uazapi) would hand the owner an echo nothing can match until the send returns, filed in the
  # meantime as a participant's message.
  def self.sends_as?(inbox)
    return false unless Whatsapp::Groups::Admission.handles_groups?(inbox)

    Whatsapp::Session::Registry.capabilities_for(inbox.channel).include?('echo_by_reserved_id')
  end

  def self.id_like?(value)
    (value.is_a?(String) || value.is_a?(Integer)) && value.to_s.match?(/\A[1-9]\d*\z/)
  end

  # Whether a message went out through another number than its conversation's. Every public
  # message of a group names the number it was sent from (Message#name_group_sending_number), its
  # own included, and only another number takes the send-as checks and capabilities.
  #
  # Against the conversation's inbox as read now: a send that waited may hold a message read
  # before the conversation moved (Whatsapp::Groups::Move).
  def self.another_number?(message)
    message.sent_via_inbox_id.present? && message.sent_via_inbox_id != (message.conversation&.inbox_id || message.inbox_id)
  end

  # The inbox a message leaves through: the one it was sent as, or its own.
  def self.sending_inbox(message)
    return message.inbox if message.sent_via_inbox_id.blank?

    Inbox.find_by(id: message.sent_via_inbox_id, account_id: message.account_id)
  end

  # Whether the inbox a message was sent as can still send it: read again at send time, since
  # the number may have left the group while the send was queued. With groups switched off
  # nothing more goes out through another number, queued or retried.
  def self.still_allowed?(message)
    return true unless another_number?(message)
    return false unless Whatsapp::Session::Registry.groups_enabled?

    inbox = sending_inbox(message)
    inbox.present? && member_membership(message.conversation.contact_id, inbox).present?
  end

  # The inbox's row in the group, while its number is still in it and the group is on there.
  def self.member_membership(group_contact_id, inbox)
    membership = ContactInbox.find_by(contact_id: group_contact_id, inbox_id: inbox.id)
    return if membership.nil? || membership.group_left? || !membership.group_enabled?
    return unless sends_as?(inbox)

    membership
  end

  # A retry or an edit is a new request to act through that number, so it takes the same access
  # the first send took, checked for whoever asks. An inbox that is gone refuses too: no other
  # number can retry or edit what it sent.
  def self.check_sender!(user:, message:)
    return check_own_number!(user: user, message: message) unless another_number?(message)

    new(user: user, conversation: message.conversation, inbox_id: message.sent_via_inbox_id).checked_inbox
  end

  # Access to the inbox the message was sent as, whether or not it is still in the group.
  # Nothing to check when that inbox is gone: no revoke can go out through it.
  def self.check_access!(user:, message:)
    return check_own_number!(user: user, message: message) unless another_number?(message)

    inbox = sending_inbox(message)
    return if inbox.nil?

    checker = new(user: user, conversation: message.conversation, inbox_id: inbox.id)
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') unless checker.accessible?(inbox)
  end

  # A message sent through the conversation's own number takes access to that number too, for a
  # retry, an edit or a revoke: an agent who sees the group only through another inbox cannot act
  # through it. Skips only the send-as capability checks, which are another number's.
  def self.check_own_number!(user:, message:)
    return if message.sent_via_inbox_id.blank?

    own_number_pick(user: user, conversation: message.conversation)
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
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') if self.class.member_membership(@conversation.contact_id, inbox).nil?

    inbox
  end

  def accessible?(inbox)
    accessible_inboxes.exists?(id: inbox.id)
  end

  # The inboxes the sender can reply through besides the conversation's own: the group is on
  # there, their number is still in it, and the sender has access to them. The oldest membership
  # first.
  def sendable_inboxes
    rows = ContactInbox.group_enabled.where(contact_id: @conversation.contact_id, group_left_at: nil)
                       .where.not(inbox_id: @conversation.inbox_id).order(:id).includes(inbox: :channel)
    accessible = accessible_inboxes.where(id: rows.map(&:inbox_id)).pluck(:id).to_set
    rows.map(&:inbox).select { |inbox| accessible.include?(inbox.id) && self.class.sends_as?(inbox) }
  end

  # Only the conversation of a group that is on, in its owner inbox, sends as another number.
  # Asked of the owner directly: Admission.replies_through? says yes to every conversation that
  # is not a WhatsApp group thread, an API inbox's included.
  def group_thread?
    contact = @conversation.contact
    return false unless contact&.group_type_group? && Whatsapp::Session::Registry.groups_enabled?
    return false unless Whatsapp::Groups::Admission.filing_owner(contact)&.inbox_id == @conversation.inbox_id

    Whatsapp::Groups::Admission.replies_through?(@conversation)
  end

  private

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

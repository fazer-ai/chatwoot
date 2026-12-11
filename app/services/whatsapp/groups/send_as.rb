# Which of the account's numbers a WhatsApp group's message leaves through. A group's conversation
# is kept in the account's system inbox (Whatsapp::Groups::SystemInbox), which has no number, so
# every outgoing action in a group names one in `sent_via_inbox_id`: sending, replying, retrying,
# editing, revoking, reacting, a template and the first message of a conversation started through
# the API. There is no default number.
#
# One rule decides whether someone may act through a number (`allowed?`): the group is on in that
# inbox, its number is still in the group, its provider sends as a group member, and the person has
# access to it. Message validates every outgoing group message against it when it is written and
# whenever a person changes it afterwards (Message#group_outbound_allowed), so a new path that
# writes or changes such a message is held to it without a check of its own.
class Whatsapp::Groups::SendAs
  class NotAllowed < StandardError; end
  # A group conversation whose membership does not hold a group's JID. Its reply, edit or
  # revoke goes nowhere rather than to whatever else the contact carries.
  class UnknownGroup < StandardError; end

  # A WhatsApp group's JID: 18 digits today, `<creator's phone>-<timestamp>` for an old group.
  # Never a phone number, which is at most 15 digits.
  GROUP_ID = /\A(?:\d{16,}|\d+-\d+)\z/

  # Whether a conversation is a WhatsApp group's, kept in the system inbox, while groups are on.
  # A group moved to replicas (#1134) is answered in its replicas: its system conversation is kept for a
  # rollback only.
  def self.group_thread?(conversation)
    conversation.present? && conversation.group_type_group? && Whatsapp::Groups::SystemInbox.system?(conversation.inbox) &&
      Whatsapp::Session::Registry.groups_enabled? && !Whatsapp::Groups::Replicas.retired_thread?(conversation)
  end

  # Whether a WhatsApp group contact's conversation can be answered, nil for any other conversation.
  # Only the group's conversation in the system inbox is answered, while the group is kept
  # (Whatsapp::Groups::Admission.kept?), and with no 24-hour window: a group has none. A group
  # contact's conversation in a real WhatsApp inbox is never answered, since it would go out to
  # whatever its contact inbox holds rather than to the group.
  def self.reply_open(conversation) # rubocop:disable Metrics/CyclomaticComplexity
    contact = conversation.contact
    return unless contact&.group_type_group? && Whatsapp::Session::Registry.groups_enabled?

    inbox = conversation.inbox
    return group_thread?(conversation) && Whatsapp::Groups::Admission.kept?(contact) if Whatsapp::Groups::SystemInbox.system?(inbox)
    # A replica (Whatsapp::Groups::Replicas) is answered like any conversation of its inbox, while
    # the inbox's number is in the group and the group is on there.
    return Whatsapp::Groups::Replicas.reply_open?(conversation) if Whatsapp::Groups::Replicas.conversation?(conversation)

    inbox.channel.is_a?(Channel::Whatsapp) ? false : nil
  end

  # The attributes a new outgoing message takes for the number the sender picked. An omitted pick
  # (nil or the empty string a form sends) is the sender's one possible number, when there is
  # exactly one, and nothing otherwise, which the message's own validation then refuses. Any other
  # value that is not an id is refused, never read as one: `"12x".to_i` is 12, and `false`, `[]`
  # or blanks are not an omission either.
  def self.attributes_for(user:, conversation:, inbox_id:, outgoing:)
    return {} unless outgoing && group_thread?(conversation)
    return default_attributes(user: user, conversation: conversation) if inbox_id.nil? || inbox_id == ''
    raise NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed') unless id_like?(inbox_id)

    { sent_via_inbox_id: inbox_id.to_i }
  end

  def self.default_attributes(user:, conversation:)
    inboxes = sendable_inboxes(user: user, conversation: conversation)
    inboxes.one? ? { sent_via_inbox_id: inboxes.first.id } : {}
  end

  # The rule. `actor` is the person acting, `inbox` the number named.
  def self.allowed?(actor:, conversation:, inbox:)
    return false unless group_thread?(conversation)
    return false if inbox.nil? || inbox.account_id != conversation.account_id || Whatsapp::Groups::SystemInbox.system?(inbox)
    return false unless member_membership(conversation.contact_id, inbox)

    accessible_inboxes(actor, conversation).exists?(id: inbox.id)
  end

  # The inbox's row in the group, while the group is on there, its number is still in it and its
  # provider sends as a member.
  def self.member_membership(group_contact_id, inbox)
    membership = ContactInbox.find_by(contact_id: group_contact_id, inbox_id: inbox.id)
    return if membership.nil? || membership.group_left? || !membership.group_enabled?
    return unless sends_as?(inbox)

    membership
  end

  # The numbers someone may act through in a group, the oldest membership first.
  def self.sendable_inboxes(user:, conversation:)
    return [] unless group_thread?(conversation)

    # Joined to the inboxes: a deleted inbox's rows outlive it until its async destroy runs.
    rows = ContactInbox.group_enabled.joins(:inbox).where(contact_id: conversation.contact_id, group_left_at: nil).order(:id)
                       .includes(inbox: :channel)
    accessible = accessible_inboxes(user, conversation).where(id: rows.map(&:inbox_id)).pluck(:id).to_set
    rows.map(&:inbox).select { |inbox| accessible.include?(inbox.id) && sends_as?(inbox) }
  end

  # Acting through an inbox takes being one of its members: an administrator is one of every
  # inbox's. A bot, an automation or an API client acting with no user acts through none. Read
  # from the conversation's account, not from Current, which a job or a nested service may reset.
  def self.accessible_inboxes(actor, conversation)
    return Inbox.none unless actor.is_a?(User)

    account_user = actor.account_users.find_by(account_id: conversation.account_id)
    return Inbox.none if account_user.nil?
    return conversation.account.inboxes if account_user.administrator?

    actor.inboxes.where(account_id: conversation.account_id)
  end

  # Whether an inbox can send in a group as a member: it takes part in groups, and its provider
  # sends under the id this app reserves (`echo_by_reserved_id`). That id is what every member
  # recognises the reply's echo by. A provider that picks its own id (uazapi) would hand the
  # other members an echo nothing can match until the send returns, filed in the meantime as a
  # participant's message.
  def self.sends_as?(inbox)
    return false unless Whatsapp::Groups::Admission.handles_groups?(inbox)

    Whatsapp::Session::Registry.capabilities_for(inbox.channel).include?('echo_by_reserved_id')
  end

  # The inbox a message talks to the provider through: in a group, the number it names and never
  # the system inbox; elsewhere, its own.
  def self.sending_inbox(message)
    return message.inbox unless group_thread?(message.conversation)
    return if message.sent_via_inbox_id.blank?

    Inbox.find_by(id: message.sent_via_inbox_id, account_id: message.account_id, whatsapp_groups_system: false)
  end

  def self.sending_channel(message)
    sending_inbox(message)&.channel
  end

  # Whether `message` was written by the number of `inbox`, which is acting on it (quoting it,
  # reacting to it, editing it): in a group, every number of the account writes as the account
  # (`outgoing`), so it is that number's own only when it names it. Elsewhere, any outgoing message.
  def self.written_by?(message, inbox)
    return message.outgoing? unless message.outgoing? && message.sent_via_inbox_id.present? && group_thread?(message.conversation)

    message.sent_via_inbox_id == inbox&.id
  end

  # The address of the account's number that wrote an outgoing group message, as the group knows it:
  # its roster row, else its phone. Nil when that inbox is gone.
  def self.author_address(message)
    author = Inbox.find_by(id: message.sent_via_inbox_id, account_id: message.account_id)
    return if author.nil?

    member = Whatsapp::Session::Owner.group_member(author.channel, message.conversation.contact)
    return Whatsapp::Session::Model::Address.for_contact(member.contact) if member

    Whatsapp::Session::Model::Address.phone(author.channel.try(:phone_number).to_s.delete('^0-9').presence)
  end

  # Who answers for a group send that is queued again by someone other than its author (a retry, a
  # reaction replaced on the same number), kept on the message for the check at send time.
  ACTOR = 'group_send_actor_id'.freeze

  def self.queued_by(user) = { ACTOR => user.id }

  # The person a queued group send is held to: whoever queued it last, else its author. Nil when
  # that person is gone, and then nobody answers for it.
  def self.queued_actor(message)
    actor_id = message.content_attributes.to_h[ACTOR]
    return User.find_by(id: actor_id) if actor_id.present?

    message.sender if message.sender.is_a?(User)
  end

  # Whether the number a group message names can still send it: read again at send time, since
  # while the send was queued the number may have left the group, the group may have been turned
  # off there or blocked, or the person who queued it may have lost access to the number or be gone.
  # With groups switched off nothing more goes out in a group.
  def self.still_allowed?(message)
    conversation = message.conversation
    return true unless group_thread?(conversation)
    return false if Contact.exists?(id: conversation.contact_id, blocked: true)

    inbox = sending_inbox(message)
    actor = queued_actor(message)
    inbox.present? && actor.present? && allowed?(actor: actor, conversation: conversation, inbox: inbox)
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

  def self.id_like?(value)
    (value.is_a?(String) || value.is_a?(Integer)) && value.to_s.match?(/\A[1-9]\d*\z/)
  end
end

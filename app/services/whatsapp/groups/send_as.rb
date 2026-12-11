# Whether and where a WhatsApp group's conversation is answered. Since checkpoint 4 (#1138) a group
# is answered only in its replicas (Whatsapp::Groups::Replicas), each through its own inbox's number:
# "Send as" in the dashboard picks which replica a reply is written in, never a number for a message
# to leave through, so no message names another inbox to be sent through any more.
class Whatsapp::Groups::SendAs
  class NotAllowed < StandardError; end
  # A group conversation whose membership does not hold a group's JID. Its reply, edit or
  # revoke goes nowhere rather than to whatever else the contact carries.
  class UnknownGroup < StandardError; end

  # A WhatsApp group's JID: 18 digits today, `<creator's phone>-<timestamp>` for an old group.
  # Never a phone number, which is at most 15 digits.
  GROUP_ID = /\A(?:\d{16,}|\d+-\d+)\z/

  # Whether a WhatsApp group contact's conversation can be answered, nil for any other conversation.
  # A replica is answered like any conversation of its inbox, while the inbox's number is in the
  # group and the group is on there. Any other conversation of a group contact in a WhatsApp inbox is
  # never answered (one an older release left, or one the upgrade still files in the system inbox),
  # since it would go out to whatever its contact inbox holds rather than to the group.
  def self.reply_open(conversation)
    contact = conversation.contact
    return unless contact&.group_type_group? && Whatsapp::Session::Registry.groups_enabled?
    return Whatsapp::Groups::Replicas.reply_open?(conversation) if Whatsapp::Groups::Replicas.conversation?(conversation)
    return false if Whatsapp::Groups::SystemInbox.system?(conversation.inbox)

    conversation.inbox.channel.is_a?(Channel::Whatsapp) ? false : nil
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
end

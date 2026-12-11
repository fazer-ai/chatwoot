# Why a WhatsApp group contact's conversation in a real inbox cannot be answered, for the notice
# shown in place of the reply window's. A group is answered in its replica of each inbox
# (Whatsapp::Groups::Replicas), and any other conversation of the group contact in a WhatsApp inbox is
# never answered (Whatsapp::Groups::SendAs.reply_open, which decides by the contact, not by the
# conversation's own type). One is left by an install that ran a release without the history merge,
# by a group whose restore failed, or by a conversation opened for the group contact while groups
# were off. A phone-paired inbox has no 24-hour window, so the reply window's notice is false there.
#
# `reason` is the first that holds, and is the same for everyone, so it travels in the conversation
# payload and its cable updates: the inbox's number left the group (`number_left`), the inbox
# cannot take part in groups (`unsupported`, a session inbox converted to Cloud), the group is off
# in this inbox (`group_off`), or it is on here and answered in its replica (`elsewhere`). Nil for an
# open replica.
class Whatsapp::Groups::ReplyNotice
  def self.reason_for(conversation)
    new(conversation).reason
  end

  # Whether the conversation carries the field at all: any conversation of a group contact, with
  # the reason or nil, so an update that clears it (the group switched here) reaches a dashboard
  # that merges updates into what it has.
  def self.carried_by?(conversation)
    conversation.contact&.group_type_group? || false
  end

  def initialize(conversation)
    @conversation = conversation
  end

  def reason
    return unless applies?

    row = membership
    return 'number_left' if row.nil? || row.group_left?
    return 'unsupported' unless Whatsapp::Groups::Admission.handles_groups?(conversation.inbox)
    return 'group_off' unless row.group_enabled?
    # A replica is answered where it is (Whatsapp::Groups::Replicas).
    return if Whatsapp::Groups::Replicas.conversation?(conversation)

    'elsewhere'
  end

  private

  attr_reader :conversation

  # The same conversations SendAs.reply_open closes in a real WhatsApp inbox.
  def applies?
    Whatsapp::Session::Registry.groups_enabled? && self.class.carried_by?(conversation) &&
      conversation.inbox&.channel.is_a?(Channel::Whatsapp) && !Whatsapp::Groups::SystemInbox.system?(conversation.inbox)
  end

  # The legacy left flag (ContactInbox#group_left?) reads the row's contact, which a list preloads
  # on the conversation only.
  def membership
    row = conversation.contact_inbox
    row.association(:contact).target ||= conversation.contact if row && row.contact_id == conversation.contact_id
    row
  end
end

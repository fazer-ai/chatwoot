# Why a WhatsApp group contact's conversation in a real inbox cannot be answered, for the notice
# shown in place of the reply window's. Such a conversation is never answered there
# (Whatsapp::Groups::SendAs.reply_open, which decides by the contact, not by the conversation's
# own type): the group is answered in its one conversation, in the account's system inbox. One is
# left in a real inbox by an install that ran a release without the history merge, by the private
# notes the merge keeps where the group is off, by a group whose restore failed, or by a
# conversation opened for the group contact while groups were off. A phone-paired inbox has no
# 24-hour window, so the reply window's notice is false there.
#
# `reason` is the first that holds, and is the same for everyone, so it travels in the conversation
# payload and its cable updates: the inbox's number left the group (`number_left`), the inbox
# cannot take part in groups (`unsupported`, a session inbox converted to Cloud), the group is off
# in this inbox (`group_off`), or it is on here and answered in its conversation (`elsewhere`).
# `thread_id`, that conversation's display id, depends on who asks: it is only given to someone who
# may open it, and only when the dashboard asks for the conversation it has open
# (Api::V1::Accounts::Conversations::GroupReplyNoticesController), never per row of a list.
class Whatsapp::Groups::ReplyNotice
  def self.reason_for(conversation)
    new(conversation).reason
  end

  # Whether the conversation carries the field at all: any conversation of a group contact, with
  # the reason or nil, so an update that clears it (the group switched, or the conversation moved
  # into the system inbox by Whatsapp::Groups::HistoryMerge) reaches a dashboard that merges
  # updates into what it has.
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

  def to_h(user_context)
    reason = self.reason
    return if reason.nil?

    { reason: reason, thread_id: thread_id(user_context) }
  end

  private

  attr_reader :conversation

  # The same conversations SendAs.reply_open closes in a real WhatsApp inbox.
  def applies?
    GroupAudience.groups_enabled? && self.class.carried_by?(conversation) &&
      conversation.inbox&.channel.is_a?(Channel::Whatsapp) && !Whatsapp::Groups::SystemInbox.system?(conversation.inbox)
  end

  # The legacy left flag (ContactInbox#group_left?) reads the row's contact, which a list preloads
  # on the conversation only.
  def membership
    row = conversation.contact_inbox
    row.association(:contact).target ||= conversation.contact if row && row.contact_id == conversation.contact_id
    row
  end

  def thread_id(user_context)
    thread = Whatsapp::Groups::SystemInbox.row_for(conversation.contact)&.conversations&.last
    return if thread.nil? || user_context[:user].nil?

    thread.display_id if ConversationPolicy.new(user_context, thread).show?
  end
end

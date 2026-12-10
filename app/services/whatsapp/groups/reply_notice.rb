# Why a WhatsApp group's conversation in a real inbox cannot be answered, for the notice shown in
# place of the reply window's. Such a conversation is never answered there
# (Whatsapp::Groups::SendAs.reply_open): the group is answered in its one conversation, in the
# account's system inbox. One is left in a real inbox by an install that ran a release without the
# history merge, by the private notes the merge keeps where the group is off, or by a group whose
# restore failed. A phone-paired inbox has no 24-hour window, so the reply window's notice is false
# there.
#
# `reason` is the first that holds: the inbox's number left the group (`number_left`), the inbox
# cannot take part in groups (`unsupported`, a session inbox converted to Cloud), the group is off
# in this inbox (`group_off`), or it is on and is answered in its conversation (`elsewhere`).
# `thread_id` is that conversation's display id, only when the person may open it.
class Whatsapp::Groups::ReplyNotice
  def self.for(conversation, user_context)
    new(conversation, user_context).to_h
  end

  def initialize(conversation, user_context)
    @conversation = conversation
    @user_context = user_context
  end

  def to_h
    return unless applies?

    { reason: reason, thread_id: thread_id }
  end

  private

  attr_reader :conversation, :user_context

  def applies?
    conversation.group_type_group? && GroupAudience.groups_enabled? && conversation.inbox.channel.is_a?(Channel::Whatsapp) &&
      !Whatsapp::Groups::SystemInbox.system?(conversation.inbox) && conversation.contact&.group_type_group?
  end

  def reason
    row = conversation.contact_inbox
    return 'number_left' if row.nil? || row.group_left?
    return 'unsupported' unless Whatsapp::Groups::Admission.handles_groups?(conversation.inbox)
    return 'group_off' unless row.group_enabled?

    'elsewhere'
  end

  def thread_id
    thread = Whatsapp::Groups::SystemInbox.row_for(conversation.contact)&.conversations&.last
    return if thread.nil? || user_context[:user].nil?

    thread.display_id if ConversationPolicy.new(user_context, thread).show?
  end
end

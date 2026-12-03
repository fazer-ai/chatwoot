# Keeps the text of a split WhatsApp reply behind the attachments it follows.
#
# WhatsApp has no caption on audio, so the reply box sends an audio bare and the text typed
# with it as the next message. Message#send_reply holds an attachment's send for two seconds
# (the file is attached after commit) and sends text at once, and uploading media takes
# longer than sending text, so without this the contact reads the text before the audio
# arrives. A text-only reply waits while an attachment created just before it in the same
# conversation is still unsent. The wait has a ceiling: an attachment that cannot be sent
# must not hold the text back for good.
module Whatsapp::SplitReplyOrder
  # How close the parts of one reply are created (the reply box sends them one after
  # another, each as soon as the previous one was created).
  SAME_REPLY = 10.seconds
  # Past this the text goes even if the attachment never did.
  MAX_HOLD = 2.minutes
  WAIT = 2.seconds

  def self.wait?(message)
    return false unless message.conversation.inbox.channel.is_a?(Channel::Whatsapp)
    return false unless message.outgoing? && !message.private?
    return false if message.attachments.any?
    return false if message.created_at < MAX_HOLD.ago

    unsent_attachment_before?(message)
  end

  def self.unsent_attachment_before?(message)
    message.conversation.messages
           .where(message_type: :outgoing, private: false, source_id: nil)
           .where.not(status: :failed)
           .where(id: ...message.id)
           .where(created_at: (message.created_at - SAME_REPLY)..)
           .joins(:attachments)
           .exists?
  end
end

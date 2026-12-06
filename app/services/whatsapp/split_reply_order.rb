# Keeps the text of a split WhatsApp reply behind the audio it follows.
#
# WhatsApp has no caption on audio, so the reply box sends an audio bare and the text typed
# with it as the next message, tagging every part of that reply with the same
# `split_reply` id, its position (`part`) and the total (`parts`). The parts are posted at
# once and Message#send_reply holds an attachment's send for two seconds (the file is
# attached after commit) while text goes at once, and uploading media takes longer than
# sending text, so without this the contact reads the text before the audio arrives.
#
# A text part waits while any earlier part of its own reply is missing (not created yet)
# or unsent. Only the parts of the same reply count, never another message of the
# conversation. The wait has a ceiling: a part that never arrives or cannot be sent must
# not hold the text back for good.
module Whatsapp::SplitReplyOrder
  KEY = 'split_reply'.freeze
  MAX_HOLD = 2.minutes
  WAIT = 2.seconds

  def self.wait?(message)
    part = part_of(message.content_attributes)
    return false if part.nil?
    return false unless holdable?(message)

    earlier = earlier_parts(message, part)
    earlier.size < part[:part] || earlier.any? { |sibling| unsent?(sibling) }
  end

  # A text reply on WhatsApp still inside the ceiling.
  def self.holdable?(message)
    whatsapp?(Whatsapp::Groups::SendAs.sending_channel(message)) &&
      message.outgoing? && !message.private? &&
      message.attachments.none? &&
      message.created_at >= MAX_HOLD.ago
  end

  # Channel::Whatsapp on any provider, and Twilio's WhatsApp, which also goes through Meta's
  # official API (its send writes the Twilio sid as source_id, or marks the message failed).
  def self.whatsapp?(channel)
    channel.is_a?(Channel::Whatsapp) || (channel.is_a?(Channel::TwilioSms) && channel.whatsapp?)
  end

  # The tag comes from the client, so anything but the shape the reply box writes reads as
  # no tag at all, never as an error that would stop the send.
  def self.part_of(content_attributes)
    split = content_attributes.is_a?(Hash) ? content_attributes[KEY] : nil
    return unless split.is_a?(Hash)

    id, part, parts = split.values_at('id', 'part', 'parts')
    return unless id.is_a?(String) && id.present? && valid_position?(part, parts)

    { id: id, part: part }
  end

  def self.valid_position?(part, parts)
    part.is_a?(Integer) && parts.is_a?(Integer) && part.between?(0, parts - 1)
  end

  # The earlier parts of the same reply, read in the database by the tag id. They were all
  # posted together, so the time range only bounds the rows the index walks.
  def self.earlier_parts(message, part)
    message.conversation.messages
           .where(account_id: message.account_id, message_type: :outgoing, private: false)
           .where(created_at: (message.created_at - MAX_HOLD)..)
           .where.not(id: message.id)
           .where("(messages.content_attributes #>> '{}')::jsonb -> '#{KEY}' ->> 'id' = ?", part[:id])
           .select(:id, :source_id, :status, :content_attributes)
           .select { |sibling| (other = part_of(sibling.content_attributes)) && other[:part] < part[:part] }
  end

  # Sent, failed or deleted: nothing more will go out for that part.
  def self.unsent?(sibling)
    sibling.source_id.nil? && !sibling.failed? && !sibling.deleted?
  end
end

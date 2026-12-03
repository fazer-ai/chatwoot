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
    part = part_of(message)
    return false if part.nil?
    return false unless holdable?(message)

    earlier = earlier_parts(message, part)
    earlier.size < part[:part] || earlier.any? { |sibling| unsent?(sibling) }
  end

  # A text reply on WhatsApp still inside the ceiling.
  def self.holdable?(message)
    message.conversation.inbox.channel.is_a?(Channel::Whatsapp) &&
      message.outgoing? && !message.private? &&
      message.attachments.none? &&
      message.created_at >= MAX_HOLD.ago
  end

  def self.part_of(message)
    split = (message.content_attributes || {})[KEY]
    return unless split.is_a?(Hash) && split['id'].present?

    { id: split['id'].to_s, part: split['part'].to_i }
  end

  # The parts of one reply are posted together, so they were all created within the
  # ceiling of each other; the window only bounds the rows read.
  def self.earlier_parts(message, part)
    message.conversation.messages
           .where(message_type: :outgoing, private: false)
           .where(created_at: (message.created_at - MAX_HOLD)..)
           .where.not(id: message.id)
           .select do |sibling|
             other = part_of(sibling)
             other && other[:id] == part[:id] && other[:part] < part[:part]
           end
  end

  def self.unsent?(sibling)
    sibling.source_id.nil? && !sibling.failed?
  end
end

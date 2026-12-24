# What a scheduled message goes out as: one message, or its file and then its text where the channel
# cannot carry both together. The same split the reply box makes (getMultipleMessagesPayload), tagged
# the same way, so on WhatsApp the text waits for the audio (Whatsapp::SplitReplyOrder).
module ScheduledMessages::MessageParts
  private

  # The params of each message, the one with the file first.
  def message_parts(scheduled_message, params)
    return [params] unless text_goes_apart?(scheduled_message)

    id = SecureRandom.uuid
    [params.merge(content: nil), params.except(:attachments)].each_with_index.map do |part, index|
      part.deep_merge(content_attributes: { Whatsapp::SplitReplyOrder::KEY => { 'id' => id, 'part' => index, 'parts' => 2 } })
    end
  end

  def text_goes_apart?(scheduled_message)
    return false unless scheduled_message.attachment.attached? && scheduled_message.content.present?
    return false if scheduled_message.template_params.present?

    channel = scheduled_message.inbox.channel
    # TikTok refuses a message with both. WhatsApp has no caption on audio and would drop the text.
    channel.is_a?(Channel::Tiktok) || (Whatsapp::SplitReplyOrder.whatsapp?(channel) && scheduled_message.attachment.audio?)
  end
end

# Account webhooks for the internal chat, which upstream does not have. Kept apart from
# WebhookListener so the listener stays close to upstream's file.
module WebhookListener::InternalChatEvents
  %i[internal_chat_message_created internal_chat_message_updated internal_chat_message_deleted].each do |event_name|
    define_method(event_name) do |event|
      message = event.data[:message]
      payload = internal_chat_message_payload(message).merge(event: event_name.to_s)
      deliver_account_webhooks(payload, message.account)
    end
  end

  def internal_chat_channel_updated(event)
    channel = event.data[:channel]
    payload = internal_chat_channel_payload(channel).merge(event: __method__.to_s)
    deliver_account_webhooks(payload, channel.account)
  end

  private

  def internal_chat_message_payload(message)
    {
      id: message.id,
      content: message.content,
      content_type: message.content_type,
      internal_chat_channel_id: message.internal_chat_channel_id,
      sender: message.sender&.push_event_data,
      account_id: message.account_id,
      created_at: message.created_at,
      updated_at: message.updated_at
    }
  end

  def internal_chat_channel_payload(channel)
    {
      id: channel.id,
      name: channel.name,
      channel_type: channel.channel_type,
      account_id: channel.account_id,
      created_at: channel.created_at,
      updated_at: channel.updated_at
    }
  end
end

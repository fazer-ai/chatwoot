json.merge!((@attachment.push_event_data || {}).merge(message_id: @message.id))

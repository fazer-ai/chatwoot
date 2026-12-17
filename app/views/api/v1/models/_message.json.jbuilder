json.id message.id
json.content message.content
json.inbox_id message.inbox_id
json.echo_id message.echo_id if message.echo_id
json.conversation_id message.conversation.display_id
json.message_type message.message_type_before_type_cast
json.content_type message.content_type
json.status message.status
json.content_attributes message.content_attributes
json.additional_attributes message.additional_attributes
json.created_at message.created_at.to_i
json.private message.private
json.source_id message.source_id
# The group message a WhatsApp group replica's row carries (MessageGroupContent), shown once in the group's consolidated timeline.
json.group_content_key message.group_content_key if message.group_shared?
json.sent_via_inbox_id message.sent_via_inbox_id if message.sent_via_inbox_id
# Named here because an agent's inbox list holds only their own inboxes.
json.sent_via_inbox_name message.sent_via_inbox&.name if message.sent_via_inbox_id
json.sender local_assigns[:sender_data] || message.sender.push_event_data if message.sender
json.attachments message.attachments.map(&:push_event_data) if message.attachments.present?

json.set! :call, message.call.push_event_data if message.content_type == 'voice_call' && message.respond_to?(:call) && message.call.present?

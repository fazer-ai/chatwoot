# This file is used to render conversation data search API response.

json.id conversation.display_id
json.uuid conversation.uuid
json.created_at conversation.created_at.to_i
json.contact do
  json.id conversation.contact.id
  json.name conversation.contact.name
end
# A WhatsApp group's conversation is kept in the hidden system inbox, never named (#1091): like
# /search/conversations, it carries the real inboxes the requester sees the group through, and no inbox.
shown = Conversations::ShownInbox.for(conversation, Current.user)
json.group_type conversation.group_type
shown_inboxes = shown.is_a?(Conversations::ShownInbox) ? shown.inboxes : nil
if shown_inboxes
  json.inbox({})
  json.inboxes shown_inboxes do |inbox|
    json.id inbox.id
    json.name inbox.name
    json.channel_type inbox.channel_type
  end
else
  json.inbox do
    json.id shown.id
    json.name shown.name
    json.channel_type shown.channel_type
  end
end
json.messages do
  json.array! conversation.messages do |message|
    json.content message.content
    json.id message.id
    json.sender_name message.sender.name if message.sender
    json.message_type message.message_type_before_type_cast
    json.created_at message.created_at.to_i
  end
end
json.account_id conversation.account_id

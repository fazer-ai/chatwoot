# The inbox a search result names. A WhatsApp group's conversation is kept in the hidden system
# inbox, which is never named (#1091): it carries `inboxes`, the real inboxes the group is seen
# through that the requester sees, its `group_type`, and no `inbox`.
shown = Conversations::ShownInbox.for(conversation, Current.user)
json.group_type conversation.group_type
if shown.is_a?(Conversations::ShownInbox)
  json.inbox({})
  json.inboxes shown.inboxes do |inbox|
    json.partial! 'inbox', formats: [:json], inbox: inbox
  end
else
  json.inbox do
    json.partial! 'inbox', formats: [:json], inbox: shown if shown.present?
  end
end

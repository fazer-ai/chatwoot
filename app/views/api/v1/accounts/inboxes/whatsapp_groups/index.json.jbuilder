json.payload @memberships do |membership|
  contact = membership.contact
  owner = @owners[membership.contact_id]
  elsewhere = owner && owner.inbox_id != membership.inbox_id
  json.contact_id contact.id
  json.name contact.name
  json.identifier contact.identifier
  json.thumbnail contact.avatar_url
  json.size contact.additional_attributes.to_h['group_size']
  json.role membership.group_role
  # Whether this inbox is where the group is actually filed: the configured owner of a
  # blocked group, or one whose number left it, files nothing.
  json.shown_here owner&.id == membership.id
  json.left membership.group_left?
  # Only a provider that sends under the reserved id can take the reply role (Whatsapp::Groups::SendAs).
  json.can_reply @can_reply
  json.last_activity_at membership.group_last_activity_at&.to_i
  json.shown_elsewhere elsewhere.present?
  json.owner_inbox do
    visible = elsewhere && @visible_inboxes[owner.inbox_id]
    if visible
      json.id visible.id
      json.name visible.name
    else
      json.nil!
    end
  end
end
json.meta do
  json.page @page
  json.has_more @has_more
end

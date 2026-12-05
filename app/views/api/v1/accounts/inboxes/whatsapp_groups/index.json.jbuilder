json.payload @memberships do |membership|
  contact = membership.contact
  owner = @owners[membership.contact_id]
  elsewhere = owner && owner.inbox_id != membership.inbox_id
  json.contact_id contact.id
  json.name contact.name
  json.identifier contact.identifier
  json.thumbnail contact.avatar_url
  json.size contact.additional_attributes.to_h['group_size']
  # Whether this inbox is where the group is actually filed: the configured owner of a
  # blocked group, or one whose number left it, files nothing.
  json.shown_here owner&.id == membership.id
  json.left membership.group_left?
  # A blocked group files nothing anywhere, whatever inbox it is set to show in: unblocking
  # the contact is what brings it back, so an inbox set to show it can still be turned off.
  json.blocked contact.blocked?
  json.owner_here membership.group_owner?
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

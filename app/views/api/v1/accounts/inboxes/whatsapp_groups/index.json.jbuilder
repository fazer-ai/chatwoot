json.payload @memberships do |membership|
  contact = membership.contact
  elsewhere = @elsewhere.fetch(membership.contact_id, { count: 0, inboxes: [] })
  json.contact_id contact.id
  json.name contact.name
  json.identifier contact.identifier
  json.thumbnail contact.avatar_url
  json.size contact.additional_attributes.to_h['group_size']
  # Whether the group is on in this inbox (Whatsapp::Groups::Enable).
  json.shown membership.group_enabled?
  json.left membership.group_left?
  # A blocked group files nothing anywhere, whatever inbox it is on in: unblocking the contact is
  # what brings it back.
  json.blocked contact.blocked?
  json.last_activity_at membership.group_last_activity_at&.to_i
  # The other inboxes the group is on in: how many, and those the caller can see by name.
  json.shown_elsewhere_count elsewhere[:count]
  json.shown_elsewhere(elsewhere[:inboxes]) do |inbox|
    json.id inbox.id
    json.name inbox.name
    # Two inboxes can share a name: the number is what tells them apart.
    json.phone_number inbox.channel.try(:phone_number)
  end
end
json.meta do
  json.page @page
  json.has_more @has_more
end

json.payload @memberships do |membership|
  contact = membership.contact
  owner = @owners[membership.contact_id]
  json.contact_id contact.id
  json.name contact.name
  json.identifier contact.identifier
  json.thumbnail contact.avatar_url
  json.size contact.additional_attributes.to_h['group_size']
  json.role membership.group_role
  json.last_activity_at membership.group_last_activity_at&.to_i
  json.owner_inbox do
    if owner && owner.inbox_id != membership.inbox_id
      json.id owner.inbox_id
      json.name owner.inbox.name
    else
      json.nil!
    end
  end
end

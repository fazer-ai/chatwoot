json.payload @memberships do |membership|
  json.inbox_id membership.inbox_id
  json.inbox_name membership.inbox.name
  json.role membership.group_role
  json.left membership.group_left?
  # Only a provider that sends under the reserved id can take the reply role (Whatsapp::Groups::SendAs).
  json.can_reply Whatsapp::Groups::SendAs.sends_as?(membership.inbox)
  json.last_activity_at membership.group_last_activity_at&.to_i
end

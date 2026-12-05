json.payload @memberships do |membership|
  json.inbox_id membership.inbox_id
  json.inbox_name membership.inbox.name
  # Whether the group is on in this inbox: only those send (Whatsapp::Groups::SendAs).
  json.shown membership.group_enabled?
  json.left membership.group_left?
  # Whether a reply in the group can go out through this inbox's number: only a provider that
  # sends under the reserved id.
  json.can_send_as Whatsapp::Groups::SendAs.sends_as?(membership.inbox)
  json.last_activity_at membership.group_last_activity_at&.to_i
end

json.payload @memberships do |membership|
  json.inbox_id membership.inbox_id
  json.inbox_name membership.inbox.name
  json.role membership.group_role
  json.left membership.group_left?
  json.last_activity_at membership.group_last_activity_at&.to_i
end

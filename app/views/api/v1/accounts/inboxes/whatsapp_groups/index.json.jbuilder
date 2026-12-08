json.payload @memberships do |membership|
  json.partial! 'api/v1/accounts/inboxes/whatsapp_groups/group', membership: membership, elsewhere_by_contact: @elsewhere
end
json.meta do
  json.page @page
  json.has_more @has_more
end

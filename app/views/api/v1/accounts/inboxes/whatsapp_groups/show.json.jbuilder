json.payload do
  json.partial! 'api/v1/accounts/inboxes/whatsapp_groups/group', membership: @membership, elsewhere_by_contact: @elsewhere
end

json.payload @memberships do |membership|
  json.partial! 'api/v1/accounts/inboxes/whatsapp_groups/group', membership: membership, elsewhere_by_contact: @elsewhere
end
json.meta do
  json.page @page
  json.per_page Api::V1::Accounts::Inboxes::WhatsappGroupsController::PER_PAGE
  json.total @total
  json.shown_total @shown_total
end

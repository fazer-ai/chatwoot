require 'rails_helper'

# An installation back from .177.1 (#1097), which showed the WhatsApp groups system inbox as an
# ordinary API inbox, may have handed its identifier to a Client API integration. None is served.
RSpec.describe 'WhatsApp groups system inbox and the Client API' do
  include_context 'with a group in two inboxes'
  include_context 'with groups filed as the system inbox release did'

  def system_inbox = Whatsapp::Groups::SystemInbox.find(account)

  before { Whatsapp::Groups::Enable.new(contact_inbox: first_row).perform }

  it 'does not find the system inbox by its identifier' do
    get "/public/api/v1/inboxes/#{system_inbox.channel.identifier}"

    expect(response).to have_http_status(:not_found)
  end

  it 'still serves an ordinary API inbox' do
    api_inbox = create(:channel_api, account: account).inbox

    get "/public/api/v1/inboxes/#{api_inbox.channel.identifier}"

    expect(response).to have_http_status(:ok)
  end

  it 'sends a group message to no contact session of the system inbox' do
    thread = Conversation.where(contact_id: group_contact.id, inbox_id: system_inbox.id).last ||
             create(:conversation, account: account, inbox: system_inbox, contact: group_contact, contact_inbox: system_row, group_type: :group)
    thread.contact_inbox.update!(hmac_verified: true)
    message = create(:message, account: account, inbox: system_inbox, conversation: thread, message_type: :incoming,
                               sender: create(:contact, account: account), content: 'oi')
    allow(ContactSessionBroadcastJob).to receive(:perform_later)

    ActionCableListener.instance.message_created(Events::Base.new(:'message.created', Time.zone.now, message: message))

    expect(ContactSessionBroadcastJob).not_to have_received(:perform_later)
  end

  it 'does not reach the group conversation from a verified session in another API inbox' do
    thread = create(:conversation, account: account, inbox: system_inbox, contact: group_contact, contact_inbox: system_row, group_type: :group)
    api_inbox = create(:channel_api, account: account).inbox
    session = create(:contact_inbox, contact: group_contact, inbox: api_inbox, hmac_verified: true)

    get "/public/api/v1/inboxes/#{api_inbox.channel.identifier}/contacts/#{session.source_id}/conversations"
    listed = response.parsed_body.pluck('id')
    get "/public/api/v1/inboxes/#{api_inbox.channel.identifier}/contacts/#{session.source_id}/conversations/#{thread.display_id}"

    expect(listed).not_to include(thread.display_id)
    expect(response).to have_http_status(:not_found)
  end
end

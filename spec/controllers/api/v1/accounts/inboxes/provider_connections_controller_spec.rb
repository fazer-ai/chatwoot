require 'rails_helper'

RSpec.describe 'Inbox provider connections API', type: :request do
  let(:account) { create(:account) }
  let(:session_channel) do
    create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false,
                              provider_connection: { 'connection' => 'close', 'error' => 'logged out' })
  end
  let(:cloud_channel) do
    create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false)
  end
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:url) { "/api/v1/accounts/#{account.id}/inboxes/provider_connections" }

  before do
    session_channel
    cloud_channel
    create(:inbox, account: account)
  end

  it 'returns the connection of the session inboxes only' do
    get url, headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:success)
    payload = response.parsed_body['payload']
    expect(payload.pluck('id')).to eq([session_channel.inbox.id])
    expect(payload.first['provider_connection']).to include('connection' => 'close', 'error' => 'logged out')
  end

  it 'gives an agent only the inboxes it belongs to, without the admin details' do
    other_session_channel = create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false,
                                                      sync_templates: false, provider_connection: { 'connection' => 'open' })
    create(:inbox_member, user: agent, inbox: session_channel.inbox)

    get url, headers: agent.create_new_auth_token, as: :json

    payload = response.parsed_body['payload']
    expect(payload.pluck('id')).to eq([session_channel.inbox.id])
    expect(payload.pluck('id')).not_to include(other_session_channel.inbox.id)
    expect(payload.first['provider_connection']).to include('connection' => 'close')
    expect(payload.first['provider_connection']).not_to have_key('error')
  end

  it 'refuses a request without credentials' do
    get url, as: :json

    expect(response).to have_http_status(:unauthorized)
  end
end

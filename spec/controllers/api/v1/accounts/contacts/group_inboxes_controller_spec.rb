require 'rails_helper'

RSpec.describe 'Contact Group Inboxes API', type: :request do
  let(:account) { create(:account) }
  let(:base_url) { "/api/v1/accounts/#{account.id}/contacts/#{group_contact.id}/group_inboxes" }
  let(:first_inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:second_inbox) do
    create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox
  end
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:group_contact) { create(:contact, account: account, identifier: ['120363000000000011', 'g.us'].join('@'), group_type: :group) }
  let!(:first_row) { create(:contact_inbox, contact: group_contact, inbox: first_inbox, source_id: '120363000000000011', group_enabled: true) }

  before { create(:contact_inbox, contact: group_contact, inbox: second_inbox, source_id: '120363000000000011') }

  it 'lists the member inboxes with whether the group is on in each, and no role' do
    get base_url, headers: admin.create_new_auth_token, as: :json

    expect(response.parsed_body['payload'].map { |row| [row['inbox_id'], row['shown']] })
      .to contain_exactly([first_inbox.id, true], [second_inbox.id, false])
    expect(response.parsed_body['payload'].first.keys).not_to include('role')
  end

  it 'says which member inboxes a reply can be sent as' do
    second_inbox.channel.update_columns(provider: 'uazapi') # rubocop:disable Rails/SkipsModelValidations

    get base_url, headers: admin.create_new_auth_token, as: :json

    expect(response.parsed_body['payload'].map { |row| [row['inbox_id'], row['can_send_as']] })
      .to contain_exactly([first_inbox.id, true], [second_inbox.id, false])
  end

  it 'lists to an agent only the inboxes the agent can see' do
    create(:inbox_member, user: agent, inbox: second_inbox)

    get base_url, headers: agent.create_new_auth_token, as: :json

    expect(response.parsed_body['payload'].pluck('inbox_id')).to eq([second_inbox.id])
  end

  it 'offers no way to change where the group is kept' do
    patch "#{base_url}/#{second_inbox.id}", headers: admin.create_new_auth_token, as: :json
    expect(response).to have_http_status(:not_found)

    post "#{base_url}/hide", headers: admin.create_new_auth_token, as: :json
    expect(response).to have_http_status(:not_found)
    expect(first_row.reload).to be_group_enabled
  end

  it 'answers not found for a contact that is not a group' do
    person = create(:contact, account: account)

    get "/api/v1/accounts/#{account.id}/contacts/#{person.id}/group_inboxes", headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:not_found)
  end
end

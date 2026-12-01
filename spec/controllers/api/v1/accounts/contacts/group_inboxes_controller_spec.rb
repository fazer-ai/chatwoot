require 'rails_helper'

RSpec.describe 'Contact Group Inboxes API', type: :request do
  let(:account) { create(:account) }
  let(:first_inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:second_inbox) do
    create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox
  end
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:group_contact) { create(:contact, account: account, identifier: ['120363000000000011', 'g.us'].join('@'), group_type: :group) }
  let!(:first_row) { create(:contact_inbox, contact: group_contact, inbox: first_inbox, source_id: '120363000000000011', group_role: :owner) }
  let!(:second_row) { create(:contact_inbox, contact: group_contact, inbox: second_inbox, source_id: '120363000000000011') }
  let(:base_url) { "/api/v1/accounts/#{account.id}/contacts/#{group_contact.id}/group_inboxes" }

  it 'lists the member inboxes with their roles' do
    get base_url, headers: admin.create_new_auth_token, as: :json

    expect(response.parsed_body['payload'].map { |row| [row['inbox_id'], row['role']] })
      .to contain_exactly([first_inbox.id, 'owner'], [second_inbox.id, 'hidden'])
  end

  it "lists to an agent only the inboxes the agent can see, without the other's role" do
    create(:inbox_member, user: agent, inbox: second_inbox)

    get base_url, headers: agent.create_new_auth_token, as: :json

    expect(response.parsed_body['payload'].pluck('inbox_id')).to eq([second_inbox.id])
  end

  it 'refuses to make owner an inbox whose number left the group' do
    second_row.mark_group_left!

    patch "#{base_url}/#{second_inbox.id}", headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(first_row.reload).to be_group_owner
  end

  it 'moves the ownership to another member inbox' do
    patch "#{base_url}/#{second_inbox.id}", headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:ok)
    expect(second_row.reload).to be_group_owner
    expect(first_row.reload).to be_group_hidden
  end

  it 'sets a member inbox to reply, keeping the owner' do
    patch "#{base_url}/#{second_inbox.id}", params: { role: 'reply' }, headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:ok)
    expect(second_row.reload).to be_group_reply
    expect(first_row.reload).to be_group_owner

    patch "#{base_url}/#{second_inbox.id}", params: { role: 'hidden' }, headers: admin.create_new_auth_token, as: :json

    expect(second_row.reload).to be_group_hidden
  end

  # Only a request with no role at all is the old one that meant owner.
  it 'refuses a blank role instead of moving the ownership' do
    patch "#{base_url}/#{second_inbox.id}", params: { role: '' }, headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(first_row.reload).to be_group_owner
  end

  it 'refuses to hide the owner row alone, which is hiding the group' do
    patch "#{base_url}/#{first_inbox.id}", params: { role: 'hidden' }, headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(first_row.reload).to be_group_owner
  end

  it 'takes the reply role away when the group is hidden' do
    second_row.update!(group_role: :reply)

    post "#{base_url}/hide", headers: admin.create_new_auth_token, as: :json

    expect(second_row.reload).to be_group_hidden
  end

  it 'hides the group' do
    post "#{base_url}/hide", headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:ok)
    expect(first_row.reload).to be_group_hidden
  end

  it 'refuses an agent' do
    post "#{base_url}/hide", headers: agent.create_new_auth_token, as: :json

    expect(response).to have_http_status(:unauthorized)
    expect(first_row.reload).to be_group_owner
  end

  it 'answers not found for a contact that is not a group' do
    person = create(:contact, account: account)

    get "/api/v1/accounts/#{account.id}/contacts/#{person.id}/group_inboxes", headers: admin.create_new_auth_token, as: :json

    expect(response).to have_http_status(:not_found)
  end
end

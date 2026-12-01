require 'rails_helper'

RSpec.describe 'Inbox WhatsApp Groups API', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:other_inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:group_contact) do
    create(:contact, account: account, identifier: ['120363000000000010', 'g.us'].join('@'), group_type: :group, name: 'Equipe',
                     additional_attributes: { 'group_size' => 12 })
  end
  let!(:row) { create(:contact_inbox, contact: group_contact, inbox: inbox, source_id: '120363000000000010', group_last_activity_at: 1.hour.ago) }
  let(:base_url) { "/api/v1/accounts/#{account.id}/inboxes/#{inbox.id}/whatsapp_groups" }

  before { allow(Contacts::SyncGroupJob).to receive(:perform_later) }

  describe 'GET index' do
    it "lists the inbox's groups with the inbox that owns each one" do
      create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_role: :owner)
      create(:contact_inbox, contact: create(:contact, account: account), inbox: inbox)
      create(:inbox_member, user: agent, inbox: inbox)

      get base_url, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      payload = response.parsed_body['payload']
      expect(payload.size).to eq(1)
      expect(payload.first).to include('contact_id' => group_contact.id, 'name' => 'Equipe', 'size' => 12, 'role' => 'hidden',
                                       'shown_elsewhere' => true, 'owner_inbox' => nil)

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first['owner_inbox']).to eq('id' => other_inbox.id, 'name' => other_inbox.name)
    end

    it 'says whether the inbox can take the reply role in its groups' do
      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('can_reply' => true)

      inbox.channel.update_columns(provider: 'uazapi') # rubocop:disable Rails/SkipsModelValidations
      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('can_reply' => false)
    end

    it 'lists a blocked group as not shown, even in the inbox configured as its owner' do
      row.update!(group_role: :owner)
      group_contact.update!(blocked: true)

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('role' => 'owner', 'shown_here' => false)
    end

    it 'lists a group whose owner was converted to Cloud as not shown there' do
      row.update!(group_role: :owner)
      inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('shown_here' => false)
    end

    it 'lists a group whose owner left it as hidden, since nothing is filed there' do
      owner = create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_role: :owner)
      owner.mark_group_left!

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('shown_elsewhere' => false, 'owner_inbox' => nil)
    end

    it 'lists the groups a page at a time, most recently active first' do
      stub_const("#{Api::V1::Accounts::Inboxes::WhatsappGroupsController}::PER_PAGE", 1)
      newer = create(:contact, account: account, identifier: ['120363000000000012', 'g.us'].join('@'), group_type: :group)
      create(:contact_inbox, contact: newer, inbox: inbox, source_id: '120363000000000012', group_last_activity_at: 1.minute.ago)

      get base_url, headers: admin.create_new_auth_token, as: :json
      expect(response.parsed_body['payload'].pluck('contact_id')).to eq([newer.id])
      expect(response.parsed_body['meta']).to include('has_more' => true)

      get base_url, params: { page: 2 }, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload'].pluck('contact_id')).to eq([group_contact.id])
      expect(response.parsed_body['meta']).to include('has_more' => false)
    end

    it 'refuses an agent who cannot see the inbox' do
      get base_url, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe 'PATCH update' do
    it 'makes the inbox the owner' do
      patch "#{base_url}/#{group_contact.id}", params: { role: 'owner' }, headers: admin.create_new_auth_token, as: :json

      expect(response).to have_http_status(:ok)
      expect(row.reload).to be_group_owner
    end

    it 'hides a group the inbox owns' do
      row.update!(group_role: :owner)

      patch "#{base_url}/#{group_contact.id}", params: { role: 'hidden' }, headers: admin.create_new_auth_token, as: :json

      expect(row.reload).to be_group_hidden
    end

    it 'refuses an agent' do
      create(:inbox_member, user: agent, inbox: inbox)

      patch "#{base_url}/#{group_contact.id}", params: { role: 'owner' }, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
      expect(row.reload).to be_group_hidden
    end

    it 'refuses a role it does not know' do
      patch "#{base_url}/#{group_contact.id}", params: { role: 'admin' }, headers: admin.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'sets the inbox to reply, and back to hidden without touching the owner' do
      owner = create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_role: :owner)

      patch "#{base_url}/#{group_contact.id}", params: { role: 'reply' }, headers: admin.create_new_auth_token, as: :json

      expect(response).to have_http_status(:ok)
      expect(row.reload).to be_group_reply

      patch "#{base_url}/#{group_contact.id}", params: { role: 'hidden' }, headers: admin.create_new_auth_token, as: :json

      expect(row.reload).to be_group_hidden
      expect(owner.reload).to be_group_owner
    end

    # A stale panel taking reply away from a row that became the owner meanwhile.
    it 'takes reply away with reply_off, which never hides the group' do
      row.update!(group_role: :owner)

      patch "#{base_url}/#{group_contact.id}", params: { role: 'reply_off' }, headers: admin.create_new_auth_token, as: :json

      expect(row.reload).to be_group_owner
    end

    # The owner already sends; making it reply would leave the group with no conversation.
    it 'refuses to set the owner to reply' do
      row.update!(group_role: :owner)

      patch "#{base_url}/#{group_contact.id}", params: { role: 'reply' }, headers: admin.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(row.reload).to be_group_owner
    end
  end
end

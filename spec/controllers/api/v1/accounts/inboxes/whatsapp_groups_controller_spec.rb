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
    it "lists the inbox's groups, whether each is on here, and the other inboxes it is on in" do
      create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)
      create(:contact_inbox, contact: create(:contact, account: account), inbox: inbox)
      create(:inbox_member, user: agent, inbox: inbox)

      get base_url, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      payload = response.parsed_body['payload']
      expect(payload.size).to eq(1)
      expect(payload.first).to include('contact_id' => group_contact.id, 'name' => 'Equipe', 'size' => 12, 'shown' => false,
                                       'shown_elsewhere_count' => 1, 'shown_elsewhere' => [])
      expect(payload.first.keys).not_to include('owner_inbox', 'owner_here', 'shown_here')

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first['shown_elsewhere'])
        .to eq([{ 'id' => other_inbox.id, 'name' => other_inbox.name, 'phone_number' => other_inbox.channel.phone_number }])
    end

    it 'names each other inbox by its number, so two inboxes with the same name can be told apart' do
      twin = create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false,
                                       phone_number: '+5511900000999').inbox
      twin.update!(name: other_inbox.name)
      [other_inbox, twin].each do |i|
        create(:contact_inbox, contact: group_contact, inbox: i, source_id: '120363000000000010', group_enabled: true)
      end

      get base_url, headers: admin.create_new_auth_token, as: :json

      elsewhere = response.parsed_body['payload'].first['shown_elsewhere']
      expect(elsewhere.pluck('name').uniq).to eq([other_inbox.name])
      expect(elsewhere.pluck('phone_number')).to eq([other_inbox.channel.phone_number, '+5511900000999'])
    end

    it 'counts only the inboxes the group is on in' do
      create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: false)
      row.update!(group_enabled: true)

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('shown' => true, 'shown_elsewhere_count' => 0)
    end

    it 'lists a blocked group as blocked, with its switch as it was left' do
      row.update!(group_enabled: true)
      group_contact.update!(blocked: true)

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('shown' => true, 'blocked' => true)
    end

    it 'turns off a blocked group in the inbox it is on in' do
      row.update!(group_enabled: true)
      group_contact.update!(blocked: true)

      patch "#{base_url}/#{group_contact.id}", params: { shown: false }, headers: admin.create_new_auth_token, as: :json

      expect(response).to have_http_status(:ok)
      expect(row.reload).not_to be_group_enabled
    end

    it 'lists a group this number left as left' do
      row.mark_group_left!

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('left' => true)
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

  describe 'POST disable_everywhere' do
    it 'turns the group off in every inbox it is on in, this one included' do
      other = create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)
      row.update!(group_enabled: true)

      post "#{base_url}/#{group_contact.id}/disable_everywhere", headers: admin.create_new_auth_token, as: :json

      expect(response).to have_http_status(:ok)
      expect([row.reload, other.reload].map(&:group_enabled?)).to all(be(false))
    end

    it 'refuses an agent' do
      create(:inbox_member, user: agent, inbox: inbox)
      row.update!(group_enabled: true)

      post "#{base_url}/#{group_contact.id}/disable_everywhere", headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
      expect(row.reload).to be_group_enabled
    end
  end

  describe 'PATCH update' do
    def show(value, user: admin)
      patch "#{base_url}/#{group_contact.id}", params: { shown: value }, headers: user.create_new_auth_token, as: :json
    end

    it 'shows the group in the inbox, and hides it again' do
      show(true)

      expect(response).to have_http_status(:ok)
      expect(row.reload).to be_group_enabled

      show(false)

      expect(response).to have_http_status(:ok)
      expect(row.reload).not_to be_group_enabled
    end

    it 'turns the group on here without touching the inbox that keeps its conversation' do
      owner = create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)

      show(true)

      expect(row.reload).to be_group_enabled
      expect(owner.reload).to be_group_enabled
    end

    it 'turns the group off here and leaves it on in the other inbox' do
      owner = create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)
      row.update!(group_enabled: true)

      show(false)

      expect(response).to have_http_status(:ok)
      expect(row.reload).not_to be_group_enabled
      expect(owner.reload).to be_group_enabled
    end

    it 'refuses to show a group whose number left it' do
      row.mark_group_left!

      show(true)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(row.reload).not_to be_group_enabled
    end

    it 'refuses an agent' do
      create(:inbox_member, user: agent, inbox: inbox)

      show(true, user: agent)

      expect(response).to have_http_status(:unauthorized)
      expect(row.reload).not_to be_group_enabled
    end

    it 'refuses anything but a JSON boolean, and the roles it used to take' do
      ['true', 1, nil, 'owner', 'reply'].each do |value|
        show(value)

        expect(response).to have_http_status(:unprocessable_entity), "accepted #{value.inspect}"
      end
      %w[owner reply hidden reply_off].each do |role|
        patch "#{base_url}/#{group_contact.id}", params: { role: role }, headers: admin.create_new_auth_token, as: :json

        expect(response).to have_http_status(:unprocessable_entity), "accepted role #{role}"
      end
      expect(row.reload).not_to be_group_enabled
    end
  end
end

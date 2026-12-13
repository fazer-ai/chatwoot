require 'rails_helper'

RSpec.describe '/api/v1/accounts/{account.id}/contacts/:id/conversations', type: :request do
  let(:account) { create(:account) }
  let(:contact) { create(:contact, account: account) }
  let(:inbox_1) { create(:inbox, account: account) }
  let(:inbox_2) { create(:inbox, account: account) }
  let(:contact_inbox_1) { create(:contact_inbox, contact: contact, inbox: inbox_1) }
  let(:contact_inbox_2) { create(:contact_inbox, contact: contact, inbox: inbox_2) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:unknown) { create(:user, account: account, role: nil) }

  before do
    create(:inbox_member, user: agent, inbox: inbox_1)
    2.times.each do
      create(:conversation, account: account, inbox: inbox_1, contact: contact, contact_inbox: contact_inbox_1)
      create(:conversation, account: account, inbox: inbox_2, contact: contact, contact_inbox: contact_inbox_2)
    end
  end

  describe 'GET /api/v1/accounts/{account.id}/contacts/:id/conversations' do
    context 'when unauthenticated user' do
      it 'returns unauthorized' do
        get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/conversations"
        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when user is logged in' do
      context 'with user as administrator' do
        it 'returns conversations from all inboxes' do
          get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/conversations", headers: admin.create_new_auth_token

          expect(response).to have_http_status(:success)
          json_response = response.parsed_body

          expect(json_response['payload'].length).to eq 4
        end
      end

      context 'with user as agent' do
        it 'returns conversations from the inboxes which agent has access to' do
          get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/conversations", headers: agent.create_new_auth_token

          expect(response).to have_http_status(:success)
          json_response = response.parsed_body

          expect(json_response['payload'].length).to eq 2
        end
      end

      context 'with user as unknown role' do
        it 'returns conversations from no inboxes' do
          get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/conversations", headers: unknown.create_new_auth_token

          expect(response).to have_http_status(:success)
          json_response = response.parsed_body

          expect(json_response['payload'].length).to eq 0
        end
      end

      it 'includes older conversations with recent activity within the 25 conversation limit' do
        create_list(:conversation, 25, account: account, inbox: inbox_1, contact: contact, contact_inbox: contact_inbox_1,
                                       created_at: 1.day.ago, last_activity_at: 1.day.ago)
        older_conversation = create(:conversation, account: account, inbox: inbox_1, contact: contact, contact_inbox: contact_inbox_1,
                                                   created_at: 1.year.ago, last_activity_at: Time.current)

        get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/conversations", headers: admin.create_new_auth_token

        expect(response).to have_http_status(:success)
        expect(response.parsed_body['payload'].length).to eq 25
        expect(response.parsed_body['payload'].first['id']).to eq older_conversation.display_id
      end
    end
  end

  describe 'GET /api/v1/accounts/{account.id}/contacts/:id/conversations with a conversation id' do
    let!(:older) do
      create(:conversation, account: account, inbox: inbox_1, contact: contact, contact_inbox: contact_inbox_1, created_at: 3.days.ago)
    end
    let!(:current) do
      create(:conversation, account: account, inbox: inbox_1, contact: contact, contact_inbox: contact_inbox_1, created_at: 2.days.ago)
    end
    let!(:newer) do
      create(:conversation, account: account, inbox: inbox_1, contact: contact, contact_inbox: contact_inbox_1, created_at: 1.day.ago)
    end

    it 'returns the conversation with the ones created around it' do
      get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/conversations",
          params: { conversation_id: current.display_id }, headers: admin.create_new_auth_token

      expect(response).to have_http_status(:success)

      expect(response.parsed_body['payload'].pluck('id')).to eq [older.display_id, current.display_id, newer.display_id]
    end

    it 'returns no earlier conversation for the first one' do
      get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/conversations",
          params: { conversation_id: older.display_id }, headers: admin.create_new_auth_token

      expect(response).to have_http_status(:success)

      expect(response.parsed_body['payload'].pluck('id')).to eq [older.display_id, current.display_id]
    end

    it 'skips conversations the agent cannot access' do
      create(:conversation, account: account, inbox: inbox_2, contact: contact, contact_inbox: contact_inbox_2, created_at: 36.hours.ago)

      get "/api/v1/accounts/#{account.id}/contacts/#{contact.id}/conversations",
          params: { conversation_id: current.display_id }, headers: agent.create_new_auth_token

      expect(response.parsed_body['payload'].pluck('id')).to eq [older.display_id, current.display_id, newer.display_id]
    end
  end

  # A WhatsApp group is filed in one replica per inbox (Whatsapp::Groups::Replicas): the other inboxes'
  # replicas are the same group seen through another number, not earlier conversations of it.
  describe 'GET /api/v1/accounts/{account.id}/contacts/:id/conversations with a group replica id' do
    let(:group) { create(:contact, account: account, identifier: %w[120363000000000077 g.us].join('@'), group_type: :group) }
    let(:whatsapp_inboxes) do
      %w[+5511900000071 +5511900000072].map do |phone|
        create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                  received_messages: false).inbox
      end
    end
    let(:rows) do
      whatsapp_inboxes.map { |inbox| ContactInbox.create!(inbox: inbox, contact: group, source_id: '120363000000000077', group_enabled: true) }
    end

    around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

    def replica(index, created_at)
      create(:conversation, account: account, inbox: whatsapp_inboxes[index], contact: group, contact_inbox: rows[index],
                            group_type: :group, created_at: created_at)
    end

    it "walks only the replica inbox's own conversations with the group" do
      own_older = replica(0, 5.days.ago)
      replica(1, 4.days.ago)
      current = replica(0, 3.days.ago)
      replica(1, 2.days.ago)
      own_newer = replica(0, 1.day.ago)

      get "/api/v1/accounts/#{account.id}/contacts/#{group.id}/conversations",
          params: { conversation_id: current.display_id }, headers: admin.create_new_auth_token

      expect(response.parsed_body['payload'].pluck('id')).to eq [own_older.display_id, current.display_id, own_newer.display_id]
    end

    it 'has no neighbour when the other replicas are the only other conversations of the group' do
      replica(1, 2.days.ago)
      current = replica(0, 1.day.ago)
      replica(1, 1.hour.ago)

      get "/api/v1/accounts/#{account.id}/contacts/#{group.id}/conversations",
          params: { conversation_id: current.display_id }, headers: admin.create_new_auth_token

      expect(response.parsed_body['payload'].pluck('id')).to eq [current.display_id]
    end

    it 'keeps an existing replica history to its inbox after groups are switched off' do
      replica(1, 2.days.ago)
      current = replica(0, 1.day.ago)

      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
        get "/api/v1/accounts/#{account.id}/contacts/#{group.id}/conversations",
            params: { conversation_id: current.display_id }, headers: admin.create_new_auth_token
      end

      expect(response.parsed_body['payload'].pluck('id')).to eq [current.display_id]
    end
  end
end

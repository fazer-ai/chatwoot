require 'rails_helper'

# The account switch for WhatsApp group replicas and the "Also in" links between replicas (#1128).
RSpec.describe 'WhatsApp group replicas', type: :request do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  describe 'the account switch' do
    it 'is off by default, and an administrator turns it on and off' do
      get "/api/v1/accounts/#{account.id}", headers: admin.create_new_auth_token, as: :json
      expect(response.parsed_body.dig('settings', 'whatsapp_group_replicas')).to be_nil

      patch "/api/v1/accounts/#{account.id}", params: { whatsapp_group_replicas: true }, headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(account.reload.settings['whatsapp_group_replicas']).to be(true)

      patch "/api/v1/accounts/#{account.id}", params: { whatsapp_group_replicas: false }, headers: admin.create_new_auth_token, as: :json
      expect(account.reload.settings['whatsapp_group_replicas']).to be(false)
    end

    it 'cannot be changed by an agent' do
      patch "/api/v1/accounts/#{account.id}", params: { whatsapp_group_replicas: true }, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
      expect(account.reload.settings['whatsapp_group_replicas']).to be_nil
    end
  end

  describe 'Also in' do
    let(:group) { create(:contact, account: account, identifier: %w[120363000000000009 g.us].join('@'), group_type: :group, name: 'Equipe') }
    let(:inboxes) do
      %w[+5511900000011 +5511900000012 +5511900000013].map do |phone|
        create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                  received_messages: false).inbox
      end
    end
    let!(:replicas) do
      inboxes.map do |inbox|
        row = ContactInbox.create!(inbox: inbox, contact: group, source_id: '120363000000000009', group_enabled: true)
        create(:conversation, account: account, inbox: inbox, contact: group, contact_inbox: row, group_type: :group)
      end
    end

    before do
      account.update!(settings: { 'whatsapp_group_replicas' => true })
      create(:inbox_member, user: agent, inbox: inboxes[0])
      create(:inbox_member, user: agent, inbox: inboxes[1])
    end

    it "lists the group's conversations in the other inboxes the person may open" do
      get "/api/v1/accounts/#{account.id}/conversations/#{replicas[0].display_id}/group_replicas",
          headers: agent.create_new_auth_token, as: :json

      expect(response.parsed_body['replicas']).to eq([{ 'id' => replicas[1].display_id, 'inbox_id' => inboxes[1].id,
                                                        'inbox_name' => inboxes[1].name }])
    end

    it "leaves out the group contact's conversations that are not replicas" do
      api_inbox = create(:inbox, account: account)
      create(:conversation, account: account, inbox: api_inbox, contact: group)

      get "/api/v1/accounts/#{account.id}/conversations/#{replicas[0].display_id}/group_replicas",
          headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['replicas'].pluck('inbox_id')).to eq(inboxes[1..].map(&:id))
    end

    it 'refuses to edit or revoke on WhatsApp from a replica that is read only in its inbox' do
      sent = create(:message, account: account, inbox: inboxes[0], conversation: replicas[0], message_type: :outgoing, content: 'oi',
                              source_id: '3EB0RO')
      ContactInbox.find_by!(inbox: inboxes[0], contact: group).update!(group_enabled: false)
      base = "/api/v1/accounts/#{account.id}/conversations/#{replicas[0].display_id}/messages/#{sent.id}"

      patch "#{base}/edit_content", params: { content: 'outro' }, headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      delete base, headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(sent.reload.content).to eq('oi')
    end

    it 'marks the replica as answered through its own inbox, with no Send as' do
      get "/api/v1/accounts/#{account.id}/conversations/#{replicas[0].display_id}", headers: agent.create_new_auth_token, as: :json

      expect(response.parsed_body['group_replica']).to be(true)
      expect(Conversations::EventDataPresenter.new(replicas[0]).push_data[:group_replica]).to be(true)
    end

    it 'lists nothing once the switch is off and the groups went back to the system inbox' do
      account.update!(settings: { 'whatsapp_group_replicas' => false })
      perform_enqueued_jobs(only: Whatsapp::Groups::ReplicasOffJob)

      get "/api/v1/accounts/#{account.id}/conversations/#{replicas[0].display_id}/group_replicas",
          headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['replicas']).to eq([])
      get "/api/v1/accounts/#{account.id}/conversations/#{replicas[0].display_id}", headers: admin.create_new_auth_token, as: :json
      expect(response.parsed_body).not_to have_key('group_replica')
    end
  end
end

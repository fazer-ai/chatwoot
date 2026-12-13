require 'rails_helper'

# What the account API may do to a WhatsApp group replica's messages (#1158). A group message's text
# and file live once, in the group's GroupMessageContent, and every replica's row of it points there
# by the WhatsApp id (MessageGroupContent). Only the provider says which WhatsApp id a row is: a
# `source_id` sent by an API client is the caller's word, so a row created through the API keeps its
# own text and never reads, fills or rewrites the record another inbox's replica shows.
RSpec.describe 'WhatsApp group replica: messages written through the account API', type: :request do
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:group) { create(:contact, account: account, identifier: %w[120363000000000058 g.us].join('@'), group_type: :group, name: 'Obra') }
  let(:inboxes) do
    %w[+5511900000058 +5511900000059].map do |phone|
      create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                received_messages: false).inbox
    end
  end
  let!(:replicas) { inboxes.map { |inbox| replica_of(inbox) } }
  # The agent's own API token: the agent sees the first inbox, not the second.
  let(:headers) { { api_access_token: agent.access_token.token } }
  let(:base) { "/api/v1/accounts/#{account.id}/conversations" }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before { create(:inbox_member, user: agent, inbox: inboxes[0]) }

  def replica_of(inbox)
    row = ContactInbox.create!(inbox: inbox, contact: group, source_id: '120363000000000058', group_enabled: true)
    create(:conversation, account: account, inbox: inbox, contact: group, contact_inbox: row, group_type: :group)
  end

  # What a provider writes when it delivers a group message to a replica.
  def delivered(replica, source_id, content)
    create(:message, account: account, inbox: replica.inbox, conversation: replica, message_type: :incoming, content: content,
                     source_id: source_id, sender: group)
  end

  def post_message(replica, params)
    post "#{base}/#{replica.display_id}/messages", params: params, headers: headers, as: :json
  end

  def shared_text(source_id)
    GroupMessageContent.find_by(group_contact_id: group.id, source_id: source_id)&.content
  end

  context 'when the WhatsApp id is already held by another inbox' do
    let!(:other_row) { delivered(replicas[1], 'WAID-HELD', 'só a caixa B viu isto') }

    it "keeps the caller's text on its row and leaves the other inbox's message alone" do
      post_message(replicas[0], content: 'texto do cliente', message_type: 'outgoing', source_id: 'WAID-HELD')

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['content']).to eq('texto do cliente')
      row = Message.find(response.parsed_body['id'])
      expect(row.group_message_content_id).to be_nil
      expect(row.content).to eq('texto do cliente')
      expect(other_row.reload.content).to eq('só a caixa B viu isto')
      expect(shared_text('WAID-HELD')).to eq('só a caixa B viu isto')
    end

    it 'keeps it apart when the message opens a conversation' do
      post base, params: { inbox_id: inboxes[0].id, contact_id: group.id, message: { content: 'abertura', source_id: 'WAID-HELD' } },
                 headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      row = Message.find_by!(conversation_id: Conversation.find_by!(display_id: response.parsed_body['id'], account: account).id,
                             source_id: 'WAID-HELD')
      expect(row.group_message_content_id).to be_nil
      expect(row.content).to eq('abertura')
      expect(shared_text('WAID-HELD')).to eq('só a caixa B viu isto')
    end

    it "cannot change the other inbox's message by editing its own row" do
      post_message(replicas[0], content: 'texto do cliente', message_type: 'outgoing', source_id: 'WAID-HELD')
      row = Message.find(response.parsed_body['id'])
      stub_request(:patch, "https://baileys.api/connections/#{inboxes[0].channel.phone_number}/messages")
        .to_return(status: 200, body: { success: true }.to_json, headers: { 'Content-Type' => 'application/json' })

      patch "#{base}/#{replicas[0].display_id}/messages/#{row.id}/edit_content", params: { content: 'reescrito' }, headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(row.reload.content).to eq('reescrito')
      expect(other_row.reload.content).to eq('só a caixa B viu isto')
      expect(shared_text('WAID-HELD')).to eq('só a caixa B viu isto')
    end
  end

  context 'when the WhatsApp id has not reached any inbox yet' do
    it "does not plant the caller's text for the provider's later delivery to another inbox" do
      post_message(replicas[0], content: 'texto plantado', message_type: 'outgoing', source_id: 'WAID-LATER')

      expect(response).to have_http_status(:ok)
      expect(GroupMessageContent.where(group_contact_id: group.id, source_id: 'WAID-LATER')).to be_empty

      other_row = delivered(replicas[1], 'WAID-LATER', 'a mensagem de verdade')

      expect(other_row.reload.content).to eq('a mensagem de verdade')
      expect(shared_text('WAID-LATER')).to eq('a mensagem de verdade')
      expect(Message.find(response.parsed_body['id']).content).to eq('texto plantado')
    end
  end

  it 'still shares what the provider delivers to the two inboxes' do
    row_a = delivered(replicas[0], 'WAID-BOTH', 'chegou nas duas')
    row_b = delivered(replicas[1], 'WAID-BOTH', 'chegou nas duas')

    expect(row_a.group_message_content_id).to be_present
    expect(row_b.group_message_content_id).to eq(row_a.group_message_content_id)
  end

  # Deleting from the dashboard a message already on WhatsApp revokes it in the group, as WhatsApp's
  # own "delete for everyone" does, through the replica's number. Kept on purpose (#1114).
  describe 'deleting a sent message in a replica' do
    let(:sent) do
      create(:message, account: account, inbox: inboxes[0], conversation: replicas[0], message_type: :outgoing, content: 'enviada',
                       source_id: 'WAID-SENT', sender: agent)
    end

    it 'revokes it in the WhatsApp group through the DELETE endpoint' do
      revoke = stub_request(:delete, "https://baileys.api/connections/#{inboxes[0].channel.phone_number}/messages")
               .with { |request| JSON.parse(request.body).dig('key', 'id') == 'WAID-SENT' }
               .to_return(status: 200, body: { success: true }.to_json, headers: { 'Content-Type' => 'application/json' })

      perform_enqueued_jobs(only: Messages::DeleteOnChannelJob) do
        delete "#{base}/#{replicas[0].display_id}/messages/#{sent.id}", headers: headers, as: :json
      end

      expect(response).to have_http_status(:ok)
      expect(sent.reload.content_attributes['deleted']).to be(true)
      expect(revoke).to have_been_requested.once
      expect(a_request(:delete, "https://baileys.api/connections/#{inboxes[0].channel.phone_number}/messages")
        .with { |request| JSON.parse(request.body)['jid'] == group.identifier }).to have_been_made.once
    end
  end
end

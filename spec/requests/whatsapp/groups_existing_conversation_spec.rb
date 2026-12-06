require 'rails_helper'

# Account#inboxes leaves the hidden system inbox out (#1050, M2), and a WhatsApp group's
# conversation is kept there. Everything that reaches an existing conversation or message has to
# keep working for a group's: opening it, listing it, filtering, searching, exporting it and the
# payload of its webhooks. Each of these goes through the conversation's own inbox (the
# association) or through the inboxes it is seen through (GroupAudience), never through
# Account#inboxes, which would answer 404 or nil for it.
describe 'An existing WhatsApp group conversation, with the system inbox out of Account#inboxes', type: :request do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent_x) { agent_of(inbox_x) }
  let(:agent_z) { agent_of(create(:inbox, account: account)) }
  let(:base) { "/api/v1/accounts/#{account.id}" }
  let(:conversation_path) { "#{base}/conversations/#{group_conversation.display_id}" }

  before { group_on_in(inbox_x, inbox_y) }

  describe 'opening' do
    it 'returns the conversation and its messages, in the system inbox, to whoever sees it' do
      [admin, agent_x].each do |user|
        get conversation_path, headers: user.create_new_auth_token, as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body['inbox_id']).to eq(system_inbox.id)

        get "#{conversation_path}/messages", headers: user.create_new_auth_token, as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body['payload']).not_to be_empty
      end
    end

    it 'is not found for someone who does not see it' do
      get conversation_path, headers: agent_z.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unauthorized).or have_http_status(:not_found)
    end
  end

  describe 'listing' do
    def listed_ids(user, **params)
      get "#{base}/conversations", params: params, headers: user.create_new_auth_token
      expect(response).to have_http_status(:ok)
      response.parsed_body.dig('data', 'payload').pluck('id')
    end

    it 'lists it for whoever sees it, and under each inbox it is on in' do
      expect(listed_ids(admin)).to include(group_conversation.display_id)
      expect(listed_ids(agent_x)).to include(group_conversation.display_id)
      expect(listed_ids(agent_x, inbox_id: inbox_x.id)).to include(group_conversation.display_id)
      expect(listed_ids(admin, inbox_id: inbox_y.id)).to include(group_conversation.display_id)
      expect(listed_ids(agent_z)).not_to include(group_conversation.display_id)
    end

    it 'is not a filter: filtering by the system inbox lists nothing' do
      expect(listed_ids(admin, inbox_id: system_inbox.id)).to be_empty
    end

    it 'lists it among the group contact\'s conversations' do
      get "#{base}/contacts/#{group_contact.id}/conversations", headers: agent_x.create_new_auth_token, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['payload'].pluck('id')).to include(group_conversation.display_id)
    end

    it 'finds it in search for whoever sees it' do
      get "#{base}/search/conversations", params: { q: group_conversation.display_id.to_s }, headers: agent_x.create_new_auth_token
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('payload', 'conversations').pluck('id')).to include(group_conversation.display_id)
    end
  end

  describe 'assignable agents' do
    def assignable_ids
      get "#{base}/assignable_agents", params: { inbox_ids: [system_inbox.id], conversation_id: group_conversation.display_id },
                                       headers: admin.create_new_auth_token
      expect(response).to have_http_status(:ok)
      response.parsed_body['payload'].pluck('id')
    end

    it 'are the agents of the inboxes it is on in and the administrators, never members of the system inbox' do
      agent_x
      agent_z
      expect(assignable_ids).to include(agent_x.id, admin.id)
      expect(assignable_ids).not_to include(agent_z.id)
    end

    it 'are the administrators only once it is off everywhere' do
      agent_x
      group_off_in(inbox_x)
      group_off_in(inbox_y)

      expect(assignable_ids).to contain_exactly(admin.id)
    end
  end

  describe 'exporting' do
    it 'emails its transcript' do
      expect do
        post "#{conversation_path}/transcript", params: { email: 'equipe@example.com' }, headers: agent_x.create_new_auth_token, as: :json
      end.to have_enqueued_mail(ConversationReplyMailer, :conversation_transcript)
      expect(response).to have_http_status(:ok)
    end

    it 'puts the system inbox in the inboxes report CSV, with its conversation' do
      get "/api/v2/accounts/#{account.id}/reports/inboxes", params: { since: 1.day.ago.to_i.to_s, until: 1.day.from_now.to_i.to_s },
                                                            headers: admin.create_new_auth_token
      expect(response).to have_http_status(:ok)
      row = CSV.parse(response.body).find { |line| line.first == system_inbox.name }
      expect(row).to be_present
      expect(row[2].to_i).to be >= 1
    end
  end

  describe 'webhook payload' do
    let(:sent) { [] }

    before do
      allow(WebhookJob).to receive(:perform_later) { |url, payload, *| sent << [url, payload.with_indifferent_access] }
    end

    it 'carries the system inbox and the conversation, for an account webhook' do
      create(:webhook, account: account, url: 'https://hooks.example.com/all')

      perform_enqueued_jobs(only: EventDispatcherJob) { deliver(inbox_y, group_message('WEBHOOK-1', text: 'chegou')) }

      created = sent.find { |url, payload| url == 'https://hooks.example.com/all' && payload[:event] == 'message_created' }&.last
      expect(created).to be_present
      expect(created.dig(:inbox, :id)).to eq(system_inbox.id)
      expect(created.dig(:conversation, :id)).to eq(group_conversation.display_id)
      expect(created[:content]).to eq('chegou')
    end

    it 'does not send its message or conversation events to a webhook restricted to a real inbox' do
      create(:webhook, account: account, url: 'https://hooks.example.com/x', inbox: inbox_x)

      perform_enqueued_jobs(only: EventDispatcherJob) { deliver(inbox_x, group_message('WEBHOOK-2', text: 'chegou')) }

      expect(sent).not_to be_empty

      # Contact events carry no inbox and reach every webhook, as upstream.
      to_x = sent.filter_map { |url, payload| payload[:event] if url == 'https://hooks.example.com/x' }
      expect(to_x.grep(/\A(message|conversation)_/)).to be_empty
    end
  end
end

require 'rails_helper'

RSpec.describe 'Conversation Agent Bot Transfer API', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:entry_bot) { create(:agent_bot, account: account) }
  let(:specialist_bot) { create(:agent_bot, account: account) }
  let(:person) { create(:user, account: account, role: :agent) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox, status: :pending, ai_assignee: entry_bot) }
  let(:url) { "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/agent_bot_transfer" }
  let(:headers) { { api_access_token: entry_bot.access_token.token } }
  let(:body) do
    {
      agent_bot_id: specialist_bot.id,
      expected_status: 'pending', expected_assignee_type: 'AgentBot', expected_assignee_id: entry_bot.id
    }
  end

  before { create(:inbox_member, inbox: inbox, user: person) }

  def transfer(changes = {}, request_headers = headers)
    post url, params: body.merge(changes), headers: request_headers, as: :json
  end

  def state
    { 'current_status' => conversation.reload.status, 'current_assignee_type' => conversation.assignee_type,
      'current_assignee_id' => conversation.assigned_entity&.id }
  end

  it 'refuses an unauthenticated request' do
    transfer({}, {})

    expect(response).to have_http_status(:unauthorized)
  end

  it 'hands the conversation to the bot when it is as expected, in the name of the caller' do
    transfer

    expect(response).to have_http_status(:success)
    expect(response.parsed_body).to eq(
      'current_status' => 'pending', 'current_assignee_type' => 'AgentBot', 'current_assignee_id' => specialist_bot.id
    )
    expect(state).to eq(response.parsed_body)
    expect(Conversations::ActivityMessageJob).to have_been_enqueued.with(
      conversation, hash_including(content: "Assigned to #{specialist_bot.name} by #{entry_bot.name}")
    )
  end

  it 'takes the conversation from the person the caller named' do
    conversation.update!(assignee: person, status: :open)

    transfer(expected_status: 'open', expected_assignee_type: 'User', expected_assignee_id: person.id)

    expect(response).to have_http_status(:success)
    expect(state).to eq('current_status' => 'pending', 'current_assignee_type' => 'AgentBot', 'current_assignee_id' => specialist_bot.id)
    expect(conversation.assignee).to be_nil
  end

  it 'takes null as nobody holding the conversation' do
    conversation.update!(ai_assignee: nil)

    transfer(expected_assignee_type: nil, expected_assignee_id: nil)

    expect(response).to have_http_status(:success)
    expect(conversation.reload.ai_assignee).to eq(specialist_bot)
  end

  it 'leaves the conversation with the person who took it, and says who holds it' do
    conversation.update!(assignee: person, status: :open)

    transfer

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include('current_status' => 'open', 'current_assignee_type' => 'User', 'current_assignee_id' => person.id)
    expect(state).to eq(response.parsed_body.except('error'))
  end

  it 'does not answer as a changed conversation when the inbox refuses the takeover' do
    conversation.inbox.update!(prevent_assignment_takeover: true)
    conversation.update!(assignee: person)
    other = create(:user, account: account, role: :agent)
    create(:inbox_member, inbox: conversation.inbox, user: other)

    post url, params: body.merge(expected_assignee_type: 'User', expected_assignee_id: person.id),
              headers: { api_access_token: other.access_token.token }, as: :json

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.keys).to eq(['error'])
    expect(conversation.reload.assignee).to eq(person)
  end

  it 'takes a Captain assistant as an expectation, which a conversation held by a bot does not meet' do
    transfer(expected_assignee_type: 'Captain::Assistant')

    expect(response).to have_http_status(:conflict)
    expect(conversation.reload.ai_assignee).to eq(entry_bot)
  end

  it 'leaves the conversation with another bot that took it meanwhile' do
    other_bot = create(:agent_bot, account: account)
    conversation.update!(ai_assignee: other_bot)

    transfer

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['current_assignee_id']).to eq(other_bot.id)
    expect(conversation.reload.ai_assignee).to eq(other_bot)
  end

  it 'does not take a user for the bot of the same id' do
    twin = create(:user, account: account, id: 90_000_001)
    bot = create(:agent_bot, account: account, id: twin.id)
    conversation.update!(assignee: twin)

    transfer(expected_assignee_id: bot.id)

    expect(response).to have_http_status(:conflict)
    expect(conversation.reload.assignee).to eq(twin)
  end

  it 'does not reopen a conversation resolved meanwhile, whose assignee is the same' do
    conversation.update!(status: :resolved)

    transfer

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body['current_status']).to eq('resolved')
    expect(conversation.reload).to be_resolved
  end

  it 'decides from the row under the lock, not from the one the request loaded' do
    allow_any_instance_of(Conversation).to receive(:with_lock).and_wrap_original do |original, *args, &block| # rubocop:disable RSpec/AnyInstance
      Conversation.where(id: conversation.id).update_all(assignee_id: person.id, assignee_agent_bot_id: nil, ai_assignee_type: nil) # rubocop:disable Rails/SkipsModelValidations
      original.call(*args, &block)
    end

    transfer

    expect(response).to have_http_status(:conflict)
    expect(conversation.reload.assignee).to eq(person)
  end

  it 'does not answer as transferred when the bot is deleted while the request waits for the lock' do
    allow_any_instance_of(Conversation).to receive(:with_lock).and_wrap_original do |original, *args, &block| # rubocop:disable RSpec/AnyInstance
      AgentBot.where(id: specialist_bot.id).delete_all
      original.call(*args, &block)
    end

    transfer

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.keys).to eq(['error'])
    expect(state).to eq('current_status' => 'pending', 'current_assignee_type' => 'AgentBot', 'current_assignee_id' => entry_bot.id)
  end

  [
    { expected_status: nil }, { expected_status: 'closed' }, { expected_status: 'resolved' },
    { expected_assignee_id: nil }, { expected_assignee_type: nil }, { expected_assignee_type: 'Team' },
    { agent_bot_id: 0 }, { agent_bot_id: nil }
  ].each do |invalid|
    it "refuses #{invalid} and changes nothing" do
      transfer(invalid)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(conversation.reload.ai_assignee).to eq(entry_bot)
    end
  end

  it 'refuses a request that does not say who it expected' do
    conversation.update!(ai_assignee: nil)

    post url, params: body.except(:expected_assignee_type, :expected_assignee_id), headers: headers, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(conversation.reload.ai_assignee).to be_nil
  end

  it 'refuses a bot of another account' do
    transfer(agent_bot_id: create(:agent_bot, account: create(:account)).id)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(conversation.reload.ai_assignee).to eq(entry_bot)
  end
end

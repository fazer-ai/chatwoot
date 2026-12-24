require 'rails_helper'

# The consolidated view of a WhatsApp group's replicas (#1131): one list entry per group, one
# timeline, and the panel with each replica's state.
RSpec.describe 'WhatsApp group consolidated view', type: :request do
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:other_agent) { create(:user, account: account, role: :agent) }
  let(:group) { create(:contact, account: account, identifier: %w[120363000000000031 g.us].join('@'), group_type: :group, name: 'Obra') }
  let(:inboxes) do
    %w[+5511900000031 +5511900000032 +5511900000033].map do |phone|
      create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                received_messages: false).inbox
    end
  end
  let!(:replicas) do
    inboxes.each_with_index.map do |inbox, index|
      row = ContactInbox.create!(inbox: inbox, contact: group, source_id: '120363000000000031', group_enabled: true)
      create(:conversation, account: account, inbox: inbox, contact: group, contact_inbox: row, group_type: :group,
                            last_activity_at: (10 - index).minutes.ago, agent_last_seen_at: nil)
    end
  end
  let(:headers) { agent.create_new_auth_token }
  let(:base) { "/api/v1/accounts/#{account.id}/conversations" }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    # The agent sees the first two inboxes, not the third.
    create(:inbox_member, user: agent, inbox: inboxes[0])
    create(:inbox_member, user: agent, inbox: inboxes[1])
  end

  def group_message(source_id, at:, replicas_in: replicas, **attributes)
    replicas_in.map do |replica|
      create(:message, account: account, inbox: replica.inbox, conversation: replica, message_type: :incoming, content: "texto #{source_id}",
                       source_id: source_id, sender: group, created_at: at, **attributes)
    end
  end

  def list(params = {})
    get base, params: params, headers: headers, as: :json
    response.parsed_body['data']
  end

  describe 'the conversation list' do
    let!(:direct) { create(:conversation, account: account, inbox: inboxes[0], last_activity_at: 5.minutes.ago) }

    it 'shows a group once, as the replica with the latest activity, carrying the state of the visible ones' do
      replicas[0].update!(status: :pending)

      data = list(status: 'all')

      ids = data['payload'].pluck('id')
      expect(ids).to contain_exactly(replicas[1].display_id, direct.display_id)
      entry = data['payload'].find { |row| row['id'] == replicas[1].display_id }
      expect(entry['group_entry'].pluck('id')).to contain_exactly(replicas[0].display_id, replicas[1].display_id)
      expect(entry['group_entry'].find { |row| row['id'] == replicas[0].display_id }['status']).to eq('pending')
      expect(data['meta']['all_count']).to eq(2)
    end

    it 'counts the group once in every tab' do
      replicas[0].update!(assignee: agent)
      replicas[1].update!(assignee: agent)

      meta = list['meta']

      expect(meta).to include('mine_count' => 1, 'all_count' => 2, 'unassigned_count' => 1)
    end

    it 'builds the entry from the replicas that match the filters' do
      replicas[1].update!(status: :resolved)

      entry = list['payload'].find { |row| row['group_entry'] }

      expect(entry['id']).to eq(replicas[0].display_id)
      expect(entry['group_entry'].pluck('id')).to eq([replicas[0].display_id])
    end

    it "shows each inbox's replica as a plain conversation when filtered by inbox" do
      data = list(inbox_id: inboxes[1].id)

      expect(data['payload'].pluck('id')).to eq([replicas[1].display_id])
      expect(data['payload'].first).not_to have_key('group_entry')
      expect(data['payload'].first['group_unread_keys']).to eq([])
    end

    it 'counts the group messages not seen in any visible replica once each' do
      group_message('M1', at: 3.minutes.ago)
      group_message('M2', at: 2.minutes.ago)
      replicas[0].update!(agent_last_seen_at: 1.minute.ago)
      group_message('M3', at: Time.current)

      entry = list['payload'].find { |row| row['group_entry'] }

      keys = entry['group_entry'].flat_map { |row| row['unread_keys'] }.uniq
      expect(keys.size).to eq(3)
      expect(entry['group_entry'].find { |row| row['id'] == replicas[0].display_id }['unread_keys'].size).to eq(1)
    end

    def filter(payload)
      post "#{base}/filter", params: { payload: payload }, headers: headers, as: :json
      response.parsed_body
    end

    def status_condition(values)
      { attribute_key: 'status', filter_operator: 'equal_to', values: values, query_operator: nil }
    end

    it 'shows a group once in a filter that does not select an inbox, counted once' do
      replicas[0].update!(status: :pending)

      body = filter([status_condition(%w[open pending])])

      ids = body['payload'].pluck('id')
      expect(ids).to contain_exactly(replicas[1].display_id, direct.display_id)
      entry = body['payload'].find { |row| row['id'] == replicas[1].display_id }
      expect(entry['group_entry'].pluck('id')).to contain_exactly(replicas[0].display_id, replicas[1].display_id)
      expect(body['meta']['all_count']).to eq(2)
    end

    it 'keeps each replica in a filter that selects an inbox' do
      body = filter([{ attribute_key: 'inbox_id', filter_operator: 'equal_to', values: [inboxes[0].id], query_operator: nil }])

      expect(body['payload'].pluck('id')).to contain_exactly(replicas[0].display_id, direct.display_id)
      expect(body['payload'].none? { |row| row.key?('group_entry') }).to be(true)
    end
  end

  describe 'the consolidated timeline' do
    it 'shows each group message once, every visible note tagged with its inbox, and nothing of a replica the person cannot see' do
      group_message('M1', at: 4.minutes.ago)
      group_message('M2', at: 3.minutes.ago)
      note_a = create(:message, account: account, inbox: inboxes[0], conversation: replicas[0], message_type: :outgoing, private: true,
                                content: 'nota A')
      note_b = create(:message, account: account, inbox: inboxes[1], conversation: replicas[1], message_type: :outgoing, private: true,
                                content: 'nota B')
      create(:message, account: account, inbox: inboxes[2], conversation: replicas[2], message_type: :outgoing, private: true, content: 'nota C')

      get "#{base}/#{replicas[0].display_id}/messages", params: { consolidated: true }, headers: headers, as: :json

      payload = response.parsed_body['payload']
      expect(payload.pluck('content').grep(/texto/)).to eq(['texto M1', 'texto M2'])
      notes = payload.select { |message| message['private'] }
      expect(notes.pluck('id')).to contain_exactly(note_a.id, note_b.id)
      expect(notes.map { |note| [note['id'], note['inbox_id']] }).to contain_exactly([note_a.id, inboxes[0].id], [note_b.id, inboxes[1].id])
    end

    it "keeps the account's own row of a message over the echoes the other numbers received" do
      sent = create(:message, account: account, inbox: inboxes[1], conversation: replicas[1], message_type: :outgoing, content: 'resposta',
                              source_id: 'OUT1', created_at: 1.minute.ago)
      echo = create(:message, account: account, inbox: inboxes[0], conversation: replicas[0], message_type: :incoming, content: 'resposta',
                              source_id: 'OUT1', sender: group, created_at: 1.minute.ago,
                              content_attributes: { Whatsapp::Groups::Replicas::ACCOUNT_AUTHOR => inboxes[1].id })
      expect(echo.reload.group_message_content_id).to eq(sent.reload.group_message_content_id)

      get "#{base}/#{replicas[0].display_id}/messages", params: { consolidated: true }, headers: headers, as: :json

      expect(response.parsed_body['payload'].pluck('id')).to eq([sent.id])
      expect(response.parsed_body['payload'].first['group_content_key']).to eq("g#{sent.group_message_content_id}")
    end

    it 'pages backwards across replicas' do
      25.times { |index| group_message("P#{index}", at: (30 - index).minutes.ago) }

      get "#{base}/#{replicas[0].display_id}/messages", params: { consolidated: true }, headers: headers, as: :json
      first_page = response.parsed_body['payload']
      get "#{base}/#{replicas[0].display_id}/messages", params: { consolidated: true, before: first_page.first['id'] }, headers: headers, as: :json
      second_page = response.parsed_body['payload']

      expect(first_page.size).to eq(20)
      expect((first_page + second_page).pluck('content').uniq.size).to eq(25)
    end

    it 'pages backwards from a cursor in another replica, by time even when ids are not in time order' do
      # Imported history: the first row written is the newest.
      25.times do |index|
        create(:message, account: account, inbox: inboxes[1], conversation: replicas[1], message_type: :outgoing, private: true,
                         content: "antiga #{index}", created_at: (index + 1).hours.ago)
      end

      get "#{base}/#{replicas[0].display_id}/messages", params: { consolidated: true }, headers: headers, as: :json
      first_page = response.parsed_body['payload']
      get "#{base}/#{replicas[0].display_id}/messages", params: { consolidated: true, before: first_page.first['id'] }, headers: headers, as: :json
      second_page = response.parsed_body['payload']

      expect((first_page + second_page).pluck('content').uniq.size).to eq(25)
    end

    it 'is the plain timeline without the flag' do
      group_message('M1', at: 1.minute.ago)

      get "#{base}/#{replicas[0].display_id}/messages", headers: headers, as: :json

      expect(response.parsed_body['payload'].pluck('conversation_id').uniq).to eq([replicas[0].display_id])
    end
  end

  describe 'the replicas panel' do
    it "lists every visible replica with its state, the conversation's own included" do
      replicas[1].update!(assignee: other_agent, status: :pending)
      create(:inbox_member, user: other_agent, inbox: inboxes[1])

      get "#{base}/#{replicas[0].display_id}/group_replicas", params: { consolidated: true }, headers: headers, as: :json

      rows = response.parsed_body['replicas']
      expect(rows.pluck('id')).to eq([replicas[0].display_id, replicas[1].display_id])
      expect(rows.last).to include('status' => 'pending', 'inbox_name' => inboxes[1].name, 'reply_open' => true)
      expect(rows.last['assignee']).to include('id' => other_agent.id)
    end

    # Picked under "Send as", a replica that cannot be answered shows its own reason (#1156).
    it 'says why a replica cannot be answered' do
      replicas[1].contact_inbox.update!(group_left_at: 1.hour.ago)

      get "#{base}/#{replicas[0].display_id}/group_replicas", params: { consolidated: true }, headers: headers, as: :json

      rows = response.parsed_body['replicas'].index_by { |row| row['id'] }
      expect(rows[replicas[0].display_id]).to include('reply_open' => true, 'group_reply_reason' => nil)
      expect(rows[replicas[1].display_id]).to include('reply_open' => false, 'group_reply_reason' => 'number_left')
    end

    # Picked under "Send as", a replica pending with a bot locks the reply as it does when opened (#1158).
    it 'says which replica a bot holds' do
      bot = create(:agent_bot, account: account)
      replicas[1].update_columns(status: Conversation.statuses[:pending], ai_assignee_type: 'AgentBot', assignee_agent_bot_id: bot.id) # rubocop:disable Rails/SkipsModelValidations
      replicas[0].update!(assignee: agent)

      get "#{base}/#{replicas[0].display_id}/group_replicas", params: { consolidated: true }, headers: headers, as: :json

      rows = response.parsed_body['replicas'].index_by { |row| row['id'] }
      expect(rows[replicas[1].display_id]).to include('status' => 'pending', 'assignee_type' => 'AgentBot',
                                                      'assignee' => nil, 'ai_assignee' => { 'id' => bot.id, 'name' => bot.name },
                                                      'updated_at' => replicas[1].reload.updated_at.floor(6).to_f)
      expect(rows[replicas[0].display_id]).to include('assignee_type' => 'User', 'ai_assignee' => nil)
    end

    it 'marks every visible replica seen, and leaves the others alone' do
      group_message('M1', at: 1.minute.ago)

      post "#{base}/#{replicas[0].display_id}/group_replicas/seen", headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(replicas[0].reload.agent_last_seen_at).to be_present
      expect(replicas[1].reload.agent_last_seen_at).to be_present
      expect(replicas[2].reload.agent_last_seen_at).to be_nil
    end
  end
end

require 'rails_helper'

# The hidden inbox WhatsApp groups are kept in (Whatsapp::Groups::SystemInbox) is a storage detail
# and is never shown to anyone (#1091). Every endpoint that lists inboxes or names a conversation's
# inbox is read here, by an administrator, who sees the most, and none may carry it: not its id
# where an inbox is listed, and not its name anywhere. A group's conversation is named after the
# real inboxes it is seen through instead.
describe 'WhatsApp groups system inbox hidden everywhere', type: :request do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:admin) { create(:user, account: account, role: :administrator, name: 'Admin') }
  let(:agent_x) { agent_of(inbox_x) }
  let(:base) { "/api/v1/accounts/#{account.id}" }
  let(:reports) { "/api/v2/accounts/#{account.id}" }
  let(:range) { { since: 1.day.ago.to_i.to_s, until: 1.day.from_now.to_i.to_s } }
  # A name no other output carries, so any path that still reads the stored name shows up here. The stored name
  # itself is the neutral 'WhatsApp' (#1100), which an honest output may also print as the channel.
  let(:system_name) { 'System inbox sentinel' }

  before do
    inbox_x.update!(name: 'Vendas')
    inbox_y.update!(name: 'Suporte')
    group_on_in(inbox_x, inbox_y)
    system_inbox.update!(name: system_name)
    Current.user = admin
    create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                     content: 'resposta', sender: admin, sent_via_inbox_id: inbox_x.id, source_id: 'WA-OUT-1')
    Current.reset
  end

  def read(path, params = {}, user: admin)
    get path, params: params, headers: user.create_new_auth_token
    expect(response).to have_http_status(:success), "#{path} answered #{response.status}"
    response.body
  end

  def expect_hidden(body, ids: [])
    expect(body).not_to include(system_name)
    expect(ids.map(&:to_i)).not_to include(system_inbox.id)
  end

  describe 'inbox lists' do
    it 'lists no system inbox, whatever the caller asks for' do
      asks = [{}, { include_system: true }]
      [admin, agent_x].each do |user|
        asks.each do |params|
          body = read("#{base}/inboxes", params, user: user)
          expect_hidden(body, ids: JSON.parse(body)['payload'].pluck('id'))
        end
      end
    end
  end

  describe 'conversation payload' do
    it 'carries the real inboxes the group is seen through, never the system inbox' do
      [[admin, [inbox_x.id, inbox_y.id]], [agent_x, [inbox_x.id]]].each do |user, ids|
        body = read("#{base}/conversations/#{group_conversation.display_id}", user: user)
        expect(JSON.parse(body)['audience_inbox_ids']).to match_array(ids)
      end
    end
  end

  describe 'conversation message search' do
    it 'names a group after the real inboxes the requester sees' do
      [[admin, %w[Vendas Suporte]], [agent_x, %w[Vendas]]].each do |user, names|
        body = read("#{base}/conversations/search", { q: 'resposta' }, user: user)
        result = JSON.parse(body)['payload'].find { |c| c['id'] == group_conversation.display_id }
        expect(result).to be_present, "#{user.name} found no group conversation"
        expect_hidden(body, ids: JSON.parse(body)['payload'].map { |c| c.dig('inbox', 'id') })
        expect(result['inboxes'].pluck('name')).to eq(names)
      end
    end
  end

  describe 'contacts' do
    it 'lists no system inbox among the group contact inboxes' do
      contact = group_conversation.contact
      expect(contact.contact_inboxes.map(&:inbox_id)).to include(system_inbox.id)
      body = read("#{base}/contacts/#{contact.id}", { include_contact_inboxes: true })
      expect_hidden(body, ids: JSON.parse(body)['payload']['contact_inboxes'].map { |ci| ci.dig('inbox', 'id') })
    end
  end

  describe 'pages opened by URL' do
    it 'answers for the system inbox exactly as for an inbox that does not exist' do
      missing = Inbox.maximum(:id) + 1000
      [system_inbox.id, missing].map do |id|
        get "#{base}/inboxes/#{id}", headers: admin.create_new_auth_token
        show = response.status
        get "#{base}/inbox_members/#{id}", headers: admin.create_new_auth_token
        members = response.status
        get "#{base}/conversations", params: { inbox_id: id, status: 'all' }, headers: admin.create_new_auth_token
        [show, members, response.parsed_body.dig('data', 'meta'), response.parsed_body.dig('data', 'payload')]
      end => [system, nothing]
      expect(system).to eq(nothing)
      expect(system.first(2)).to eq([404, 404])
    end
  end

  describe 'automation rules saved with the system inbox as a condition' do
    let(:rule) do
      create(:automation_rule, account: account, event_name: 'message_created',
                               conditions: [{ attribute_key: 'inbox_id', filter_operator: 'equal_to', values: [system_inbox.id],
                                              query_operator: nil }],
                               actions: [{ action_name: 'add_label', action_params: ['grupo'] }])
    end

    it 'can still be turned off and saved with the condition kept' do
      patch "#{base}/automation_rules/#{rule.id}", params: { active: false }, headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(rule.reload.active).to be(false)

      patch "#{base}/automation_rules/#{rule.id}",
            params: { name: 'Renomeada', conditions: rule.conditions, actions: rule.actions },
            headers: admin.create_new_auth_token, as: :json
      expect(response).to have_http_status(:success)
      expect(rule.reload.conditions.first['values']).to eq([system_inbox.id])
      expect(response.body).not_to include(system_name)
    end
  end

  describe 'search' do
    it 'names the group conversation after its real inboxes, for an administrator and for an agent' do
      { admin => %w[Vendas Suporte], agent_x => %w[Vendas] }.each do |user, names|
        body = read("#{base}/search/conversations", { q: group_source_id }, user: user)
        result = JSON.parse(body)['payload']['conversations'].find { |row| row['id'] == group_conversation.display_id }
        expect(result).to be_present
        expect_hidden(body, ids: [result.dig('inbox', 'id')].compact)
        expect(result['inboxes'].pluck('name')).to eq(names)
      end
    end
  end

  describe 'reports' do
    it 'has no system inbox row in the inbox summary' do
      body = read("#{reports}/summary_reports/inbox", range)
      expect_hidden(body, ids: JSON.parse(body).pluck('id'))
    end

    it 'has no system inbox row in the inbox CSV export' do
      expect_hidden(read("#{reports}/reports/inboxes", range))
    end

    it 'has no system inbox row in the outgoing messages by inbox' do
      body = read("#{reports}/reports/outgoing_messages_count", range.merge(group_by: 'inbox'))
      expect_hidden(body, ids: JSON.parse(body).pluck('id'))
    end

    it 'counts a group reply under the inbox it was sent through' do
      body = read("#{reports}/reports/outgoing_messages_count", range.merge(group_by: 'inbox'))
      row = JSON.parse(body).find { |line| line['id'] == inbox_x.id }
      expect(row).to include('name' => 'Vendas', 'outgoing_messages_count' => 1)
    end

    it 'counts a group first response as WhatsApp in the first response distribution' do
      create(:reporting_event, account: account, inbox: system_inbox, conversation: group_conversation, name: 'first_response', value: 60)
      body = read("#{reports}/reports/first_response_time_distribution", range)
      expect(JSON.parse(body)).to eq('Channel::Whatsapp' => { '0-1h' => 1, '1-4h' => 0, '4-8h' => 0, '8-24h' => 0, '24h+' => 0 })
    end

    it 'keeps the group conversation in the account totals' do
      body = read("#{reports}/reports/summary", range.merge(type: 'account'))
      expect(JSON.parse(body)['conversations_count']).to eq(account.conversations.where(created_at: 1.day.ago..1.day.from_now).count)
      expect(account.conversations.where(inbox_id: system_inbox.id)).to exist
    end

    it 'has no system inbox row in the inbox by label matrix' do
      body = read("#{reports}/reports/inbox_label_matrix", range)
      expect_hidden(body, ids: JSON.parse(body)['inboxes'].pluck('id'))
    end

    it 'names the group conversation of a drilldown after its real inboxes' do
      body = read("#{reports}/reports/drilldown",
                  range.merge(metric: 'conversations_count', type: 'account', group_by: 'day',
                              bucket_timestamp: Time.zone.now.beginning_of_day.to_i.to_s))
      record = JSON.parse(body)['payload'].map { |row| row['conversation'] }.find { |row| row['id'] == group_conversation.id }
      expect(record).to be_present
      expect_hidden(body, ids: [record['inbox_id']])
      expect(record['inbox_name']).to eq('Vendas, Suporte')
    end

    it 'refuses the system inbox as a drilldown target' do
      get "#{reports}/reports/drilldown",
          params: range.merge(metric: 'conversations_count', type: 'inbox', id: system_inbox.id, group_by: 'day',
                              bucket_timestamp: Time.zone.now.beginning_of_day.to_i.to_s),
          headers: admin.create_new_auth_token
      expect(response).to have_http_status(:not_found)
    end
  end

  describe 'texts written for a person' do
    it 'titles the new conversation push after the inboxes the agent sees' do
      notification = Notification.new(account: account, user: agent_x, notification_type: 'conversation_creation',
                                      primary_actor: group_conversation)
      expect(notification.push_message_title).to include('Vendas')
      expect(notification.push_message_title).not_to include(system_name)
    end

    it 'names the inboxes the agent sees in the new conversation email' do
      allow_any_instance_of(AgentNotifications::ConversationNotificationsMailer) # rubocop:disable RSpec/AnyInstance
        .to receive(:smtp_config_set_or_development?).and_return(true)
      mail = AgentNotifications::ConversationNotificationsMailer.with(account: account)
                                                                .conversation_creation(group_conversation, agent_x, nil).deliver_now
      expect(mail.subject).to include('Vendas')
      expect(mail.subject).not_to include('Suporte')
      expect(mail.subject + mail.body.encoded).not_to include(system_name)
    end

    it 'fills {{inbox.name}} in a group reply with the number it is sent through' do
      Current.user = admin
      message = create(:message, conversation: group_conversation, inbox: system_inbox, account: account,
                                 message_type: :outgoing, content: 'Aqui é {{inbox.name}}', sender: admin,
                                 sent_via_inbox_id: inbox_y.id, source_id: 'WA-OUT-LIQUID')
      expect(message.reload.content).to eq('Aqui é Suporte')
    ensure
      Current.reset
    end

    it 'names no inbox in a group private note, whose readers may see the group through different inboxes' do
      Current.user = admin
      note = create(:message, conversation: group_conversation, inbox: system_inbox, account: account,
                              message_type: :outgoing, private: true, content: 'Caixa: {{inbox.name}}.', sender: admin)
      expect(note.reload.content).to eq('Caixa: .')
    ensure
      Current.reset
    end

    it 'fills {{inbox.name}} in a scheduled group reply with the number it will be sent through' do
      scheduled = create(:scheduled_message, account: account, inbox: system_inbox, conversation: group_conversation,
                                             author: admin, content: 'Aqui é {{inbox.name}}', sent_via_inbox_id: inbox_y.id)
      expect(scheduled.reload.content).to eq('Aqui é Suporte')
    end

    it 'names a group after the account in mail to a customer or a team, and in a CSAT text' do
      account.update!(name: 'Loja Exemplo')
      droppables = lambda do |mailer_class|
        mailer = mailer_class.send(:new)
        mailer.instance_variable_set(:@conversation, group_conversation)
        mailer.instance_variable_set(:@account, account)
        mailer.send(:liquid_droppables)[:inbox].name
      end
      expect(droppables.call(ConversationReplyMailer)).to eq('Loja Exemplo')
      expect(droppables.call(TeamNotifications::AutomationNotificationMailer)).to eq('Loja Exemplo')
      expect(CsatSurveys::LiquidResolver.new(conversation: group_conversation).resolve('{{inbox.name}}')).to eq('Loja Exemplo')
    end

    it 'sends the group transcript under the account name' do
      account.update!(name: 'Loja Exemplo')
      expect(system_inbox.reload.sanitized_business_name).to eq('Loja Exemplo')
      allow_any_instance_of(ConversationReplyMailer) # rubocop:disable RSpec/AnyInstance
        .to receive(:smtp_config_set_or_development?).and_return(true)
      mail = ConversationReplyMailer.with(account: account).conversation_transcript(group_conversation, 'cliente@example.com')
                                    .deliver_now
      expect(mail[:from].to_s + mail.body.encoded).not_to include(system_name)
    end
  end
end

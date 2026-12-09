require 'rails_helper'

# Enterprise names a conversation's inbox straight from the model. A WhatsApp group's conversation is kept in the
# system inbox, which reads as its account (#1100), so those outputs name the account. Enterprise code is unchanged, so
# this spec lives in CE (spec/enterprise mirrors upstream) and runs only when Enterprise is loaded.
RSpec.describe 'WhatsApp groups system inbox in Enterprise outputs', if: ChatwootApp.enterprise? do # rubocop:disable RSpec/DescribeClass
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:old_name) { 'Grupos do WhatsApp' }
  let!(:hook) { create(:integrations_hook, account: account) }
  let(:monitor) { create(:conversation_monitor, account: account, name: 'Grupos', condition: 'x', slack_channel_id: 'C0') }
  let(:slack_client) { instance_double(Slack::Web::Client, chat_postMessage: true) }

  before do
    group_on_in(inbox_x, inbox_y)
    allow(Slack::Web::Client).to receive(:new).and_return(slack_client)
  end

  it 'prints no internal inbox name in the monitor alert' do
    ConversationMonitors::SlackAlertService.new(monitor: monitor, conversation: group_conversation, hook: hook).perform

    expect(slack_client).to have_received(:chat_postMessage) do |payload|
      expect(payload.to_json).not_to include(old_name)
      expect(payload[:blocks][3][:fields].first[:text]).to eq("*Inbox*\n#{account.name}")
    end
  end

  describe 'breached SLA export', type: :request do
    it 'prints no internal inbox name in the breached SLA export' do
      account.enable_features!('sla')
      admin = create(:user, account: account, role: :administrator)
      create(:applied_sla, sla_policy: create(:sla_policy, account: account), conversation: group_conversation, sla_status: 'missed')

      get "/api/v1/accounts/#{account.id}/applied_slas/download", headers: admin.create_new_auth_token

      expect(response).to have_http_status(:success)
      expect(response.body).not_to include(old_name)
      row = CSV.parse(response.body).compact_blank.last
      expect(row[0].to_i).to eq(group_conversation.display_id)
      expect(row[4]).to eq(account.name)
    end
  end
end

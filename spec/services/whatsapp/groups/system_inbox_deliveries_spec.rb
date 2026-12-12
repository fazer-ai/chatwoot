require 'rails_helper'

# What a release before the upgrade queued about a conversation the upgrade then moved into the WhatsApp
# groups system inbox, which nobody sees, and what still reaches it from outside (#1142).
describe 'Deliveries of a conversation in the WhatsApp groups system inbox' do # rubocop:disable RSpec/DescribeClass
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:group) { create(:contact, account: account, identifier: group_jid, group_type: :group, name: 'Equipe') }
  let(:agent) { create(:user, account: account, role: :administrator) }
  let(:hidden) do
    row = Whatsapp::Groups::SystemInbox.row_for!(group)
    Conversation.create!(account: account, inbox: row.inbox, contact: group, contact_inbox: row, group_type: :group, assignee: agent)
  end
  let(:visible) { create(:conversation, account: account, inbox: create(:inbox, account: account), assignee: agent) }

  def history_message(conversation, **attributes)
    message = build(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :incoming,
                              content: 'histórico juntado', **attributes)
    message.save!(validate: false)
    message
  end

  around { |example| with_modified_env(SMTP_ADDRESS: 'smtp.example.test') { example.run } }

  before { ActionMailer::Base.deliveries.clear }

  describe 'a notification mail' do
    it 'renders nothing about the hidden conversation, and still about a visible one' do
      AgentNotifications::ConversationNotificationsMailer.with(account: account).conversation_assignment(hidden, agent, nil).deliver_now
      expect(ActionMailer::Base.deliveries).to be_empty

      AgentNotifications::ConversationNotificationsMailer.with(account: account).conversation_assignment(visible, agent, nil).deliver_now
      expect(ActionMailer::Base.deliveries.size).to eq(1)
    end
  end

  describe 'an SLA mail' do
    it 'renders nothing about the hidden conversation', if: defined?(SlaPolicy) do
      sla_policy = create(:sla_policy, account: account)

      AgentNotifications::ConversationNotificationsMailer.with(account: account).sla_missed_first_response(hidden, agent, sla_policy).deliver_now

      expect(ActionMailer::Base.deliveries).to be_empty
    end
  end

  describe 'a message an API client writes' do
    it 'cannot claim to come from a moved group message' do
      key = Whatsapp::Groups::ReplicaMigration::Copier::MIGRATED_FROM
      params = ActionController::Parameters.new(content: 'oi', content_attributes: { key => 1 }).permit!
      message = Messages::MessageBuilder.new(agent, visible, params).perform

      expect(message.content_attributes).not_to have_key(key)
    end
  end

  describe 'a transcript mail' do
    it 'sends nothing of the hidden conversation' do
      history_message(hidden)

      ConversationReplyMailer.with(account: account).conversation_transcript(hidden, 'cliente@example.test').deliver_now

      expect(ActionMailer::Base.deliveries).to be_empty
    end
  end

  describe 'an email continuity reply' do
    it 'sends nothing of the hidden conversation, with or without a summary' do
      group.update!(email: 'grupo@example.test')
      queued = history_message(hidden, message_type: :outgoing)

      ConversationReplyMailer.with(account: account).reply_with_summary(hidden, queued.id).deliver_now
      ConversationReplyMailer.with(account: account).reply_without_summary(hidden, queued.id).deliver_now
      ConversationReplyMailer.with(account: account).email_reply(queued).deliver_now

      expect(ActionMailer::Base.deliveries).to be_empty
    end
  end

  describe 'an integration job' do
    it 'hands nothing of the hidden conversation to LeadSquared' do
      hook = build(:integrations_hook, app_id: 'leadsquared', account: account, settings: { access_key: 'key', secret_key: 'secret' })
      hook.save!(validate: false)
      allow(hook).to receive(:feature_allowed?).and_return(true)
      allow(Crm::Leadsquared::ProcessorService).to receive(:new).and_return(instance_double(Crm::Leadsquared::ProcessorService).as_null_object)

      HookJob.perform_now(hook, 'conversation.resolved', conversation: hidden)

      expect(Crm::Leadsquared::ProcessorService).not_to have_received(:new)
    end

    it 'posts nothing of the hidden conversation to Slack' do
      hook = create(:integrations_hook, app_id: 'slack', account: account)
      allow(Integrations::Slack::SendOnSlackService).to receive(:new).and_call_original

      SendOnSlackJob.perform_now(history_message(hidden), hook)

      expect(Integrations::Slack::SendOnSlackService).not_to have_received(:new)
    end
  end

  describe 'an automation rule with no condition' do
    it 'runs none of its actions on the hidden conversation' do
      rule = create(:automation_rule, account: account, event_name: 'conversation_created',
                                      actions: [{ 'action_name' => 'send_webhook_event', 'action_params' => ['https://hooks.example.test'] },
                                                { 'action_name' => 'send_email_transcript', 'action_params' => ['equipe@example.test'] }])
      [hidden, visible].each { |conversation| history_message(conversation) }

      expect { AutomationRules::ActionService.new(rule, account, hidden).perform }.not_to have_enqueued_job

      expect { AutomationRules::ActionService.new(rule, account, visible).perform }.to have_enqueued_job(WebhookJob)
    end
  end

  describe 'a public survey link', type: :request do
    it 'is not found for the hidden conversation, read or answered' do
      survey = history_message(hidden, message_type: :template, content_type: 'input_csat')

      get "/public/api/v1/csat_survey/#{hidden.uuid}"
      expect(response).to have_http_status(:not_found)

      patch "/public/api/v1/csat_survey/#{hidden.uuid}",
            params: { message: { submitted_values: { csat_survey_response: { rating: 1, feedback_message: 'ruim' } } } }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(survey.reload.content_attributes.to_h['submitted_values']).to be_nil
    end
  end
end

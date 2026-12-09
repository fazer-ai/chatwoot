require 'rails_helper'

# The inbox WhatsApp groups are kept in is never named to a person, and that includes data handed to an
# integration a person reads in another system (#1100): account webhooks, agent bots, Slack, LeadSquared and the
# public CSAT page. A group is named after the real inbox the message went out or came in on, else after the
# real inboxes the group is on, else after the account. The id is left as it is, since integrations route by it.
describe Conversations::ShownInbox, '.integration_name' do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  # The system inbox has no name (#1100). Giving it one no other output carries makes any path that still reads it
  # show up here.
  let(:system_name) { 'System inbox sentinel' }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:sent) do
    as_admin do
      create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                       content: 'resposta', sender: admin, sent_via_inbox_id: inbox_x.id, source_id: 'WA-OUT-1')
    end
  end
  let(:note) do
    create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                     content: 'nota', private: true)
  end

  def as_admin
    Current.user = admin
    yield
  ensure
    Current.reset
  end

  before do
    account.update!(name: 'Conta Exemplo')
    inbox_x.update!(name: 'Vendas')
    inbox_y.update!(name: 'Suporte')
    group_on_in(inbox_x, inbox_y)
    system_inbox.update!(name: system_name)
  end

  describe 'account webhook and agent bot payloads' do
    it 'names a group message after the inbox it went out on, keeping the inbox id' do
      inbox = sent.webhook_data[:inbox]

      expect(inbox).to include(id: system_inbox.id, name: 'Vendas')
    end

    it 'names an outgoing message after the inbox it was sent from, not the one that delivered the copy' do
      sent.update_columns(content_attributes: { Whatsapp::Groups::Admission::DELIVERED_BY => inbox_y.id.to_s }) # rubocop:disable Rails/SkipsModelValidations

      expect(sent.reload.webhook_data[:inbox][:name]).to eq('Vendas')
    end

    it 'names an incoming message after the inbox that delivered it' do
      incoming = create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :incoming,
                                  content: 'oi', content_attributes: { Whatsapp::Groups::Admission::DELIVERED_BY => inbox_y.id.to_s })

      expect(incoming.webhook_data[:inbox][:name]).to eq('Suporte')
    end

    it 'names a message sent on no inbox after the account, never listing the inboxes the group is on' do
      expect(note.webhook_data[:inbox][:name]).to eq('Conta Exemplo')
    end

    it 'leaves a real inbox untouched' do
      conversation = create(:conversation, account: account, inbox: inbox_x)
      message = create(:message, conversation: conversation, inbox: inbox_x, account: account)

      expect(message.webhook_data[:inbox]).to eq(inbox_x.webhook_data)
    end

    it 'names the contact inbox of a group without the system name' do
      contact_inbox = ContactInbox.find_or_create_by!(contact: group_conversation.contact, inbox: system_inbox) do |ci|
        ci.source_id = 'group-source'
      end

      expect(contact_inbox.webhook_data.to_json).not_to include(system_name)
      expect(contact_inbox.webhook_data[:inbox][:id]).to eq(system_inbox.id)
    end
  end

  describe 'Slack' do
    let(:hook) { create(:integrations_hook, account: account) }

    it 'heads the thread with the inbox the message went out on, as WhatsApp' do
      header = Integrations::Slack::SendOnSlackService.new(message: sent, hook: hook).send(:formatted_inbox_name)

      expect(header).to include('*Inbox:* Vendas (WhatsApp)')
      expect(header).not_to include(system_name)
    end

    it 'unfurls a group link without the system name' do
      service = Integrations::Slack::SlackLinkUnfurlService.new(params: {}, integration_hook: hook)
      unfurls = service.send(:generate_unfurls, 'https://example.com/x', { user_name: 'Cliente' }, system_inbox)

      expect(unfurls.to_json).not_to include(system_name)
      expect(unfurls.to_json).to include('Conta Exemplo')
      expect(unfurls.to_json).not_to include('Suporte')
    end
  end

  describe 'LeadSquared activity notes' do
    let(:hook) do
      account.enable_features('crm_integration')
      account.save!
      create(:integrations_hook, :leadsquared, account: account, settings: {
               'access_key' => 'k', 'secret_key' => 's', 'endpoint_url' => 'https://api.leadsquared.com/v2', 'timezone' => 'UTC'
             })
    end

    it 'names a group after the account, never listing the inboxes it is on' do
      sent
      notes = [Crm::Leadsquared::Mappers::ConversationMapper.map_conversation_activity(hook, group_conversation),
               Crm::Leadsquared::Mappers::ConversationMapper.map_transcript_activity(hook, group_conversation)]

      notes.each do |note|
        expect(note).not_to include(system_name)
        expect(note).to include('Conta Exemplo')
        expect(note).not_to include('Suporte')
      end
    end
  end

  describe 'public CSAT page', type: :request do
    it 'names a group after the account' do
      csat = as_admin do
        create(:message, conversation: group_conversation, inbox: system_inbox, account: account, sender: admin,
                         message_type: :template, content_type: :input_csat, sent_via_inbox_id: inbox_x.id)
      end
      get "/public/api/v1/csat_survey/#{group_conversation.uuid}"

      expect(response.body).not_to include(system_name)
      expect(JSON.parse(response.body)['inbox_name']).to eq('Conta Exemplo')
      expect(csat).to be_present
    end
  end
end

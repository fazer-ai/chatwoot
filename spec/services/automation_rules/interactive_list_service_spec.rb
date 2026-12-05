require 'rails_helper'

RSpec.describe AutomationRules::InteractiveListService do
  let(:account) { create(:account) }
  let(:rule) { create(:automation_rule, account: account) }
  let(:contact) { create(:contact, account: account, name: 'Maria Teste') }
  let(:params) do
    {
      'body' => 'Olá {{contact.name}}, escolha o atendimento:',
      'button_text' => 'Tipos de Atendimento',
      'items' => [
        { 'title' => 'Agendar consulta', 'description' => 'Marcar um horário com a equipe' },
        { 'title' => 'Resultados de exames' }
      ]
    }
  end

  def perform(conversation)
    described_class.new(rule: rule, conversation: conversation, params: params).perform
    conversation.messages.last
  end

  context 'when the inbox is WhatsApp Cloud' do
    let(:channel) { create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
    let(:conversation) { create(:conversation, account: account, inbox: channel.inbox, contact: contact) }

    it 'creates an outgoing interactive list whose rows are keyed by their titles' do
      message = perform(conversation)

      expect(message).to have_attributes(message_type: 'outgoing', content_type: 'input_select', private: false,
                                         content: 'Olá Maria Teste, escolha o atendimento:')
      expect(message.content_attributes).to include(
        'button_text' => 'Tipos de Atendimento',
        'automation_rule_id' => rule.id,
        'items' => [
          { 'title' => 'Agendar consulta', 'value' => 'Agendar consulta', 'description' => 'Marcar um horário com a equipe' },
          { 'title' => 'Resultados de exames', 'value' => 'Resultados de exames' }
        ]
      )
    end
  end

  context 'when the inbox is WhatsApp on 360dialog' do
    let(:channel) { create(:channel_whatsapp, account: account, provider: 'default', sync_templates: false, validate_provider_config: false) }
    let(:conversation) { create(:conversation, account: account, inbox: channel.inbox, contact: contact) }

    it 'creates an interactive list' do
      expect(perform(conversation).content_type).to eq('input_select')
    end
  end

  shared_examples 'a numbered text menu' do
    it 'sends the options as numbered text' do
      message = perform(conversation)

      expect(message).to have_attributes(message_type: 'outgoing', content_type: 'text', private: false)
      expect(message.content).to eq(
        "Olá Maria Teste, escolha o atendimento:\n\n" \
        "1. Agendar consulta - Marcar um horário com a equipe\n" \
        '2. Resultados de exames'
      )
      expect(message.content_attributes['automation_rule_id']).to eq(rule.id)
      expect(message.content_attributes).not_to have_key('items')
    end
  end

  context 'when the inbox is WhatsApp on Baileys, which has no list' do
    let(:channel) { create(:channel_whatsapp, account: account, provider: 'baileys', sync_templates: false, validate_provider_config: false) }
    let(:conversation) { create(:conversation, account: account, inbox: channel.inbox, contact: contact) }

    it_behaves_like 'a numbered text menu'
  end

  context 'when the inbox is not WhatsApp' do
    let(:conversation) { create(:conversation, account: account, contact: contact) }

    it_behaves_like 'a numbered text menu'
  end
end

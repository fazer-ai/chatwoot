require 'rails_helper'

RSpec.describe AutomationRules::InteractiveListService do
  let(:account) { create(:account) }
  let(:rule) { create(:automation_rule, account: account) }
  let(:contact) { create(:contact, account: account, name: 'Contato Teste') }
  let(:params) do
    {
      'body' => 'Olá {{contact.name}}, escolha o atendimento:',
      'button_text' => 'Ver opções',
      'items' => [
        { 'title' => 'Falar com vendas', 'description' => 'Planos e preços' },
        { 'title' => ' Segunda via de boleto ' }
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

    it 'creates an outgoing interactive list whose rows are keyed by their stripped titles' do
      message = perform(conversation)

      expect(message).to have_attributes(message_type: 'outgoing', content_type: 'input_select', private: false,
                                         content: 'Olá Contato Teste, escolha o atendimento:')
      expect(message.content_attributes).to include(
        'button_text' => 'Ver opções',
        'automation_rule_id' => rule.id,
        'items' => [
          { 'title' => 'Falar com vendas', 'value' => 'Falar com vendas', 'description' => 'Planos e preços' },
          { 'title' => 'Segunda via de boleto', 'value' => 'Segunda via de boleto' }
        ]
      )
    end
  end

  context 'when the WhatsApp Cloud body renders past what a list can carry' do
    let(:channel) { create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }
    let(:conversation) { create(:conversation, account: account, inbox: channel.inbox, contact: contact) }

    it 'sends the numbered text when the rendered body is over 1024 characters' do
      contact.update!(name: Array.new(10, 'Ana').join(' '))
      params['body'] = "#{'a' * 1000}{{contact.name}}"

      message = perform(conversation)

      expect(message.content_type).to eq('text')
      expect(message.content).to start_with("#{'a' * 1000}#{Array.new(10, 'Ana').join(' ')}\n\n1. Falar com vendas")
      expect(conversation.messages.count).to eq(1)
    end

    it 'sends the options alone when the body renders empty' do
      params['body'] = '{{contact.email}}'
      contact.update!(email: nil)

      message = perform(conversation)

      expect(message.content_type).to eq('text')
      expect(message.content).to eq("1. Falar com vendas - Planos e preços\n2. Segunda via de boleto")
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
        "Olá Contato Teste, escolha o atendimento:\n\n" \
        "1. Falar com vendas - Planos e preços\n" \
        '2. Segunda via de boleto'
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

    it 'renders the body once, so template syntax in a contact name stays literal' do
      contact.update!(name: '{{agent.email}}')

      expect(perform(conversation).content).to start_with('Olá {{agent.email}}, escolha o atendimento:')
    end
  end

  # The body is what the rule renders, the options are what the admin typed. Both paths have to agree on
  # that: a list sends the options as typed, so the numbered text cannot render them.
  context 'when an option carries template syntax' do
    before { params['items'] = [{ 'title' => '{{contact.name}}', 'description' => '{{agent.name}}' }, { 'title' => 'Suporte' }] }

    it 'keeps it literal in the interactive list' do
      channel = create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false)
      conversation = create(:conversation, account: account, inbox: channel.inbox, contact: contact)

      expect(perform(conversation).content_attributes['items'].first).to include('title' => '{{contact.name}}',
                                                                                 'description' => '{{agent.name}}')
    end

    it 'keeps it literal in the numbered text' do
      conversation = create(:conversation, account: account, contact: contact)

      expect(perform(conversation).content).to end_with("1. {{contact.name}} - {{agent.name}}\n2. Suporte")
    end

    # Every render leaves a `code` span alone, so escaping inside one would show the escape itself.
    it 'keeps a code span in the body as written' do
      conversation = create(:conversation, account: account, contact: contact)
      params['body'] = 'Digite `{{contact.name}}` ou {{contact.name}}:'

      expect(perform(conversation).content).to start_with("Digite `{{contact.name}}` ou Contato Teste:\n\n1. {{contact.name}}")
    end
  end

  context 'when the inbox is e-mail and the conversation has an agent' do
    let(:agent) { create(:user, account: account, name: 'Nina Atendente') }
    let(:channel) { create(:channel_email, account: account) }
    let(:conversation) { create(:conversation, account: account, inbox: channel.inbox, contact: contact, assignee: agent) }

    before do
      params['body'] = 'Atendimento por {{agent.name}}'
      params['items'] = [{ 'title' => '{{contact.name}}' }, { 'title' => 'Suporte' }]
    end

    it 'sends the HTML with the same body and options as the message' do
      message = perform(conversation)
      html = message.content_attributes.dig('email', 'html_content', 'full')

      expect(message.content).to eq("Atendimento por Nina Atendente\n\n1. {{contact.name}}\n2. Suporte")
      expect(html).to include('Atendimento por Nina Atendente')
      expect(html).to include('{{contact.name}}')
      expect(html).not_to include('Contato Teste')
      expect(message.content_attributes.dig('email', 'text_content', 'full')).to include('Atendimento por Nina Atendente')
    end
  end

  context 'when the inbox is LINE and the body renders empty' do
    let(:channel) { create(:channel_line, account: account) }
    let(:conversation) { create(:conversation, account: account, inbox: channel.inbox, contact: contact) }

    it 'delivers the options with the numbers the contact answers with' do
      params['body'] = '{{contact.email}}'
      contact.update!(email: nil)

      expect(perform(conversation).outgoing_content).to eq("1. Falar com vendas - Planos e preços\n2. Segunda via de boleto")
    end
  end
end

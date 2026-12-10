require 'rails_helper'

# WhatsApp group replicas (#1128) through the session layer (native connector X, uazapi Y).
RSpec.describe Whatsapp::Groups::Replicas do
  let(:model) { Whatsapp::Session::Model }
  let(:account) { create(:account, settings: { 'whatsapp_group_replicas' => true }) }
  let(:channel_x) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000001', provider: 'native', validate_provider_config: false,
                              sync_templates: false)
  end
  let(:channel_y) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000002', provider: 'uazapi', validate_provider_config: false,
                              sync_templates: false)
  end
  let(:inbox_x) { channel_x.inbox }
  let(:inbox_y) { channel_y.inbox }
  let(:group) { model::Address.group('120363041234567890') }
  let(:author) { model::Party.new(phone: '5541999990000', lid: '182736451928374', push_name: 'Ana Souza') }
  let(:number_x) { model::Party.new(phone: channel_x.phone_number.delete('+'), lid: nil, push_name: 'X') }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
    deliver_message(channel_x, inbound('3EB0SEEN1'))
    deliver_message(channel_y, inbound('3EB0SEEN1'))
    turn_on(inbox_x)
    turn_on(inbox_y)
  end

  def inbound(id, text: 'oi grupo', from_me: false, sender: author)
    model::InboundMessage.new(id: id, chat: group, sender: sender, from_me: from_me, timestamp: (1.minute.from_now.to_f * 1000).to_i,
                              content: model::Content::Text.new(body: text))
  end

  def deliver(channel, payload)
    Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(payload, epoch: 1, seq: 1))
  end

  def deliver_message(channel, message) = deliver(channel, model::Events::MessageReceived.new(message: message))

  def turn_on(inbox)
    Whatsapp::Groups::Enable.new(contact_inbox: inbox.contact_inboxes.find_by!(source_id: group.id)).perform
  end

  def rows(id) = Message.where(source_id: id).order(:id).to_a

  it 'files each delivery in its own inbox, sharing the content' do
    deliver_message(channel_x, inbound('3EB0R1', text: 'Bom dia'))
    deliver_message(channel_y, inbound('3EB0R1', text: 'Bom dia'))

    x_row, y_row = rows('3EB0R1')
    expect([x_row.inbox_id, y_row.inbox_id]).to eq([inbox_x.id, inbox_y.id])
    expect(x_row.group_message_content_id).to eq(y_row.group_message_content_id)
    expect(y_row.content).to eq('Bom dia')
  end

  it "stamps another number's message and keeps this phone's own as outgoing" do
    deliver_message(channel_x, inbound('3EB0OWN', from_me: true, sender: number_x, text: 'Resposta'))
    deliver_message(channel_y, inbound('3EB0OWN', sender: number_x, text: 'Resposta'))

    x_row, y_row = rows('3EB0OWN')
    expect(x_row).to be_outgoing
    expect(y_row).to be_incoming
    expect(y_row.content_attributes[described_class::ACCOUNT_AUTHOR]).to eq(inbox_x.id)
  end

  it 'takes an edit from WhatsApp once, in the shared record, and announces it on every replica' do
    deliver_message(channel_x, inbound('3EB0ED', text: 'oi'))
    deliver_message(channel_y, inbound('3EB0ED', text: 'oi'))
    updated = []
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original
    allow(Rails.configuration.dispatcher).to receive(:dispatch).with(Events::Types::MESSAGE_UPDATED, anything,
                                                                     hash_including(:message)) do |*_, payload|
      updated << payload[:message].id
    end

    deliver(channel_x, model::Events::MessageEdited.new(chat: group, message_id: '3EB0ED', content: model::Content::Text.new(body: 'oi, corrigido')))

    x_row, y_row = rows('3EB0ED')
    expect(GroupMessageContent.find(x_row.group_message_content_id).content).to eq('oi, corrigido')
    expect(y_row.content).to eq('oi, corrigido')
    expect(updated).to include(x_row.id, y_row.id)
  end

  it "keeps a person's deletion in the replica it was made in" do
    deliver_message(channel_x, inbound('3EB0DEL', text: 'segredo'))
    deliver_message(channel_y, inbound('3EB0DEL', text: 'segredo'))
    x_row, y_row = rows('3EB0DEL')

    Current.user = create(:user, account: account, role: :administrator)
    x_row.update!(content: I18n.t('conversations.messages.deleted'), content_attributes: { deleted: true })
    Current.reset

    expect(x_row.reload.content).to eq(I18n.t('conversations.messages.deleted'))
    expect(x_row.group_message_content_id).to be_nil
    expect(y_row.reload.content).to eq('segredo')
  end

  it "keeps a replica's text when a person only adds to its attributes" do
    deliver_message(channel_x, inbound('3EB0TR', text: 'bom dia'))
    x_row = rows('3EB0TR').first

    Current.user = create(:user, account: account, role: :administrator)
    x_row.update!(translations: { 'en' => 'good morning' })
    Current.reset

    expect(x_row.reload.content).to eq('bom dia')
    expect(x_row.group_message_content_id).to be_present
  end

  it 'keeps the text of the newest edit, whichever inbox delivered it' do
    deliver_message(channel_x, inbound('3EB0ED2', text: 'um'))
    deliver_message(channel_y, inbound('3EB0ED2', text: 'um'))

    deliver(channel_x, model::Events::MessageEdited.new(chat: group, message_id: '3EB0ED2', content: model::Content::Text.new(body: 'dois')))
    deliver(channel_y, model::Events::MessageEdited.new(chat: group, message_id: '3EB0ED2', content: model::Content::Text.new(body: 'três')))

    expect(rows('3EB0ED2').map { |row| row.reload.content }).to all(eq('três'))
    expect(rows('3EB0ED2').map(&:previous_content)).to all(eq('um'))
  end

  it 'files a reaction in the replica of the inbox that heard it' do
    deliver_message(channel_y, inbound('3EB0RT'))

    deliver(channel_y, model::Events::MessageReaction.new(id: '3EB0RR', chat: group, sender: author, from_me: false,
                                                          target_id: '3EB0RT', emoji: '👍', timestamp: (2.minutes.from_now.to_f * 1000).to_i))

    reaction = Message.find_by(source_id: '3EB0RR')
    expect(reaction.inbox).to eq(inbox_y)
    expect(reaction.conversation).to eq(rows('3EB0RT').first.conversation)
  end

  it 'sends groups back to the system inbox when the switch goes off, filing in the replicas until then' do
    deliver_message(channel_x, inbound('3EB0B1'))
    account.update!(settings: account.settings.merge('whatsapp_group_replicas' => false))
    deliver_message(channel_x, inbound('3EB0B1W'))
    expect(Message.find_by(source_id: '3EB0B1W').inbox).to eq(inbox_x)
    perform_enqueued_jobs(only: Whatsapp::Groups::ReplicasOffJob)

    deliver_message(channel_x, inbound('3EB0B2'))

    system_inbox = Whatsapp::Groups::SystemInbox.find(account)
    expect(Message.find_by(source_id: '3EB0B2').inbox).to eq(system_inbox)
    expect(Message.find_by(source_id: '3EB0B1').inbox).to eq(inbox_x)
  end

  it 'keeps the newest edit when an older one reaches another inbox later, and the text before the first edit' do
    deliver_message(channel_x, inbound('3EB0ORD', text: 'um'))
    deliver_message(channel_y, inbound('3EB0ORD', text: 'um'))

    deliver(channel_x, model::Events::MessageEdited.new(chat: group, message_id: '3EB0ORD', content: model::Content::Text.new(body: 'novo'),
                                                        timestamp: 2_000_000))
    deliver(channel_y, model::Events::MessageEdited.new(chat: group, message_id: '3EB0ORD', content: model::Content::Text.new(body: 'velho'),
                                                        timestamp: 1_000_000))

    x_row, y_row = rows('3EB0ORD').map(&:reload)
    expect([x_row.content, y_row.content]).to eq(%w[novo novo])
    expect(GroupMessageContent.find(x_row.group_message_content_id).previous_content).to eq('um')
    expect([x_row.previous_content, y_row.previous_content]).to eq(%w[um um])
  end

  it "finds a replica row by the group's current text only, not by an edit it took earlier" do
    deliver_message(channel_x, inbound('3EB0SRC', text: 'azul'))
    deliver_message(channel_y, inbound('3EB0SRC', text: 'azul'))
    deliver(channel_x, model::Events::MessageEdited.new(chat: group, message_id: '3EB0SRC', content: model::Content::Text.new(body: 'verde')))
    deliver(channel_y, model::Events::MessageEdited.new(chat: group, message_id: '3EB0SRC', content: model::Content::Text.new(body: 'roxo')))
    search = ->(term) { Message.where(Message.content_search_sql('ILIKE :search', account_id: account.id), search: "%#{term}%").pluck(:source_id) }

    expect(search.call('verde')).to be_empty
    expect(search.call('roxo')).to eq(%w[3EB0SRC 3EB0SRC])
  end

  it "sends the other replicas only the shared text's changes" do
    deliver_message(channel_x, inbound('3EB0ANN', text: 'oi'))
    deliver_message(channel_y, inbound('3EB0ANN', text: 'oi'))
    x_row, y_row = rows('3EB0ANN')
    sent = {}
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original
    allow(Rails.configuration.dispatcher).to receive(:dispatch).with(Events::Types::MESSAGE_UPDATED, anything,
                                                                     hash_including(:message)) do |*_, payload|
      sent[payload[:message].id] = payload[:previous_changes]
    end

    deliver(channel_x, model::Events::MessageEdited.new(chat: group, message_id: '3EB0ANN', content: model::Content::Text.new(body: 'oi!')))

    expect(sent[y_row.id].keys).to all(be_in(MessageGroupContent::SHARED_COLUMNS))
    expect(sent[x_row.id].keys).to include('content_attributes')
  end

  it "matches a content automation against a replica row's shared text" do
    deliver_message(channel_y, inbound('3EB0AUT', text: 'Preciso de ajuda URGENTE'))
    row = rows('3EB0AUT').first
    rule = create(:automation_rule, account: account, conditions: [
                    { 'values' => ['urgente'], 'attribute_key' => 'content', 'query_operator' => nil, 'filter_operator' => 'contains' }
                  ])

    expect(row[:processed_message_content]).to be_nil
    expect(AutomationRules::ConditionsFilterService.new(rule, row.conversation, { message: row, changed_attributes: {} }).perform).to be(true)
  end

  it "does not send a replica's queued reply once the group is blocked" do
    deliver_message(channel_y, inbound('3EB0BLK'))
    conversation = rows('3EB0BLK').first.conversation
    reply = create(:message, account: account, inbox: inbox_y, conversation: conversation, message_type: :outgoing, content: 'ok')
    conversation.contact.update!(blocked: true)

    expect(Whatsapp::SendOnWhatsappService.new(message: reply).send(:send_as_allowed_now?)).to be(false)
  end

  it 'leaves the replicas out of the legacy group restore' do
    deliver_message(channel_y, inbound('3EB0RST'))
    conversation = rows('3EB0RST').first.conversation

    expect(conversation.additional_attributes[ConversationGroupReplica::MARKER]).to be(true)
    expect(Whatsapp::Groups::UpgradeRestore.new.send(:group_ids)).not_to include(conversation.contact_id)
  end

  it "takes every member's replica lock to change the group's membership" do
    locked = []
    allow(Whatsapp::Session::Inbound::Locks).to receive(:with_chat_lock).and_wrap_original do |original, inbox, key, **options, &block|
      locked << [inbox.id, key]
      original.call(inbox, key, **options, &block)
    end

    Whatsapp::Groups::Disable.everywhere(inbox_x.contact_inboxes.find_by!(source_id: group.id).contact)

    expect(locked).to include([inbox_x.id, "replica:#{group.id}"], [inbox_y.id, "replica:#{group.id}"])
  end

  context 'when the switch goes off' do
    def switch_off
      account.update!(settings: account.settings.merge('whatsapp_group_replicas' => false))
      perform_enqueued_jobs(only: Whatsapp::Groups::ReplicasOffJob)
    end

    it 'still edits a message filed in the replica before' do
      deliver_message(channel_x, inbound('3EB0OFE', text: 'antes'))
      switch_off

      deliver(channel_x, model::Events::MessageEdited.new(chat: group, message_id: '3EB0OFE', content: model::Content::Text.new(body: 'depois')))

      expect(rows('3EB0OFE').map { |row| [row.inbox_id, row.reload.content] }).to eq([[inbox_x.id, 'depois']])
    end

    it 'files a message sent while the replicas filed, delivered after the switch' do
      sent_at = Time.current
      travel 10.minutes
      switch_off

      late = model::InboundMessage.new(id: '3EB0LATE', chat: group, sender: author, from_me: false,
                                       timestamp: (sent_at.to_f * 1000).to_i, content: model::Content::Text.new(body: 'atrasada'))
      deliver_message(channel_x, late)

      expect(rows('3EB0LATE').map(&:inbox)).to eq([Whatsapp::Groups::SystemInbox.find(account)])
    end
  end
end

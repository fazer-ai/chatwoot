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

  it 'keeps an edit back to an earlier text that another inbox overwrote meanwhile' do
    deliver_message(channel_x, inbound('3EB0BACK', text: 'um'))
    deliver_message(channel_y, inbound('3EB0BACK', text: 'um'))
    edit = lambda do |channel, body, at|
      deliver(channel, model::Events::MessageEdited.new(chat: group, message_id: '3EB0BACK', content: model::Content::Text.new(body: body),
                                                        timestamp: at))
    end

    edit.call(channel_x, 'verde', 1_000_000)
    edit.call(channel_y, 'roxo', 2_000_000)
    edit.call(channel_x, 'verde', 3_000_000)

    expect(rows('3EB0BACK').map { |row| row.reload.content }).to all(eq('verde'))
  end

  it "shows a contact's revoke in every replica, and a later edit through another inbox changes nothing" do
    deliver_message(channel_x, inbound('3EB0REV', text: 'ops'))
    deliver_message(channel_y, inbound('3EB0REV', text: 'ops'))

    deliver(channel_x, model::Events::MessageRevoked.new(chat: group, sender: author, message_id: '3EB0REV', message_author: author,
                                                         by: 'sender', timestamp: (2.minutes.from_now.to_f * 1000).to_i))
    deliver(channel_y, model::Events::MessageEdited.new(chat: group, message_id: '3EB0REV', content: model::Content::Text.new(body: 'outra')))

    expect(rows('3EB0REV').map { |row| row.reload.deleted_by_contact }).to all(be_truthy)
    expect(rows('3EB0REV').map(&:content)).to all(eq('ops'))
  end

  it "opens a replica for another number's message with nobody waiting and no conversation rule" do
    Conversation.where(inbox: inbox_y).destroy_all
    create(:automation_rule, account: account, event_name: 'conversation_created', conditions: [],
                             actions: [{ 'action_name' => 'add_label', 'action_params' => ['eco'] }])

    deliver_message(channel_y, inbound('3EB0FIRST', sender: number_x, text: 'Equipe, bom dia'))

    conversation = rows('3EB0FIRST').first.conversation
    expect(conversation.waiting_since).to be_nil
    expect(conversation).to be_opened_by_account_echo
    expect(AutomationRules::ActionService).not_to receive(:new)
    AutomationRuleListener.instance.conversation_created(Events::Base.new('conversation_created', Time.zone.now, conversation: conversation))
  end

  it "does not arm inactivity or tell the bot about another number's message" do
    deliver_message(channel_y, inbound('3EB0ARM', sender: number_x, text: 'automático'))
    echo = rows('3EB0ARM').first
    event = Events::Base.new('message_created', Time.zone.now, message: echo)

    expect(AutomationRules::InactivityArmingService).not_to receive(:new)
    AutomationRuleListener.instance.message_created(event)
    expect(AgentBots::WebhookJob).not_to receive(:perform_later)
    AgentBotListener.instance.message_updated(Events::Base.new('message_updated', Time.zone.now, message: echo))
  end

  it "stamps another number's reaction in a replica, and this phone's own reaction removes the dashboard's" do
    deliver_message(channel_y, inbound('3EB0RX'))
    react = lambda do |id, sender, from_me, emoji, at|
      deliver(channel_y, model::Events::MessageReaction.new(id: id, chat: group, sender: sender, from_me: from_me, target_id: '3EB0RX',
                                                            emoji: emoji, timestamp: (at.to_f * 1000).to_i))
    end

    react.call('3EB0RXA', number_x, false, '👍', 2.minutes.from_now)
    expect(Message.find_by(source_id: '3EB0RXA').content_attributes[described_class::ACCOUNT_AUTHOR]).to eq(inbox_x.id)

    conversation = rows('3EB0RX').first.conversation
    dashboard = conversation.messages.create!(account: account, inbox: inbox_y, message_type: :outgoing, content: '❤️', source_id: '3EB0RXD',
                                              content_attributes: { is_reaction: true, in_reply_to_external_id: '3EB0RX' })
    react.call('3EB0RXR', nil, true, '', 3.minutes.from_now)
    expect(dashboard.reload.content_attributes['deleted']).to be_truthy
  end

  context 'when the switch goes off, for reactions and the system row' do
    def switch_off!
      account.update!(settings: account.settings.merge('whatsapp_group_replicas' => false))
      perform_enqueued_jobs(only: Whatsapp::Groups::ReplicasOffJob)
    end

    it "files a reaction to a replica-era message in that message's inbox and conversation" do
      deliver_message(channel_x, inbound('3EB0OFR'))
      switch_off!

      deliver(channel_x, model::Events::MessageReaction.new(id: '3EB0OFRR', chat: group, sender: author, from_me: false, target_id: '3EB0OFR',
                                                            emoji: '👍', timestamp: (2.minutes.from_now.to_f * 1000).to_i))

      reaction = Message.find_by(source_id: '3EB0OFRR')
      expect([reaction.inbox_id, reaction.conversation_id]).to eq([inbox_x.id, rows('3EB0OFR').first.conversation_id])
    end

    it 'creates the system row with its boundary or not at all' do
      allow(Whatsapp::Groups::SystemInbox).to receive(:move_boundary!).and_raise(ActiveRecord::StatementInvalid, 'down')

      group_contact = inbox_x.contact_inboxes.find_by!(source_id: group.id).contact
      expect { switch_off! }.to raise_error(ActiveRecord::StatementInvalid)
      expect(ContactInbox.where(contact: group_contact, inbox: Inbox.where(whatsapp_groups_system: true))).to be_empty
    end
  end

  it "starts a replica from its own inbox's history, not from another inbox turning the group off" do
    filed_since = 1.hour.ago
    inbox_x.contact_inboxes.find_by!(source_id: group.id).update!(group_enabled: false, group_hidden_at: Time.current)
    row_y = inbox_y.contact_inboxes.find_by!(source_id: group.id)
    row_y.update!(group_enabled: false, group_filed_since: nil)

    Whatsapp::Groups::Enable.new(contact_inbox: row_y, filed_since: filed_since).perform

    expect(row_y.reload.group_filed_since.to_i).to eq(filed_since.to_i)
  end
end

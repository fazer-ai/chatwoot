require 'rails_helper'

# A WhatsApp group is one conversation in the account, kept in its system inbox (#1050): what any
# of the account's numbers writes in it lands there, resolved or not, and names the number it came
# from.
describe Whatsapp::Groups::Admission do
  # The system inbox path, kept until the move to replicas (#1134) is rolled out everywhere.
  let(:account) { create(:account, settings: { 'whatsapp_group_replicas' => false }) }
  let(:token) { 'valid_token' }
  let(:channel_x) { baileys_channel('+5511900000001', 'https://x.baileys.test') }
  let(:channel_y) { baileys_channel('+5511900000002', 'https://y.baileys.test') }
  let(:inbox_x) { channel_x.inbox.tap { |inbox| inbox.update!(name: 'Vendas') } }
  let(:inbox_y) { channel_y.inbox.tap { |inbox| inbox.update!(name: 'Suporte') } }
  let(:group_jid) { ['120363000000000077', 'g.us'].join('@') }
  let(:group_source_id) { '120363000000000077' }
  let(:timestamp) { 1.minute.from_now.to_i }
  let(:admin) { create(:user, account: account, role: :administrator) }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    stub_request(:get, /group-invite-code/).to_return(status: 200, body: { code: 'ABC' }.to_json)
    stub_request(:get, /group-request-participants-list/).to_return(status: 200, body: [].to_json)
    stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
    stub_request(:get, /group-metadata/).to_return(status: 200, body: { data: { subject: 'Equipe', participants: [] } }.to_json)
    [inbox_x, inbox_y].each { |inbox| create(:inbox_member, inbox: inbox, user: admin) }
    contact = create(:contact, account: account, identifier: group_jid, group_type: :group, name: 'Equipe')
    [inbox_x, inbox_y].each do |inbox|
      row = ContactInbox.create!(contact: contact, inbox: inbox, source_id: group_source_id)
      Whatsapp::Groups::Enable.new(contact_inbox: row).perform
    end
    deliver(inbox_x, participant_message('FIRST', 'oi'))
  end

  def baileys_channel(phone, url)
    channel = create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                        received_messages: false, provider_config: { 'webhook_verify_token' => token })
    channel.update_column(:provider_config, channel.provider_config.merge('provider_url' => url)) # rubocop:disable Rails/SkipsModelValidations
    channel.reload
  end

  def deliver(inbox, message)
    Whatsapp::IncomingMessageBaileysService.new(
      inbox: inbox, params: { webhookVerifyToken: token, event: 'messages.upsert', data: { type: 'notify', messages: [message] } }
    ).perform
  end

  def participant_message(id, text, phone: '5511912345678')
    { key: { id: id, remoteJid: group_jid, fromMe: false, participant: "#{phone}@s.whatsapp.net" },
      pushName: 'Autora', messageTimestamp: timestamp, message: { conversation: text } }
  end

  def phone_message(id, text)
    { key: { id: id, remoteJid: group_jid, fromMe: true }, messageTimestamp: timestamp, message: { conversation: text } }
  end

  def conversation = Conversation.find_by!(contact: Contact.find_by!(identifier: group_jid))
  def message(text) = Message.find_by!(content: text)

  context 'when the conversation is resolved' do
    before { conversation.update!(status: :resolved) }

    it "files what Y's phone typed in it, without reopening it or opening another" do
      conversation_id = conversation.id

      expect do
        deliver(inbox_y, phone_message('PHONE1', 'typed on the Y phone'))
        deliver(inbox_x, participant_message('PHONE2', 'typed again on the Y phone', phone: '5511900000002'))
      end.not_to change(Conversation, :count)

      typed = [message('typed on the Y phone'), message('typed again on the Y phone')]
      expect(typed).to all(have_attributes(conversation_id: conversation_id, message_type: 'outgoing', sent_via_inbox_id: inbox_y.id))
      expect(conversation.reload).to be_resolved
    end

    it "reopens the same conversation for a participant's message" do
      expect { deliver(inbox_x, participant_message('LATER', 'outra pergunta')) }.not_to change(Conversation, :count)
      expect(message('outra pergunta').conversation).to eq(conversation)
      expect(conversation.reload).to be_open
    end
  end

  describe 'the number every outgoing message names' do
    it "names the inbox's own number for what its phone typed" do
      deliver(inbox_x, phone_message('OWN1', 'typed on the X phone'))

      expect(message('typed on the X phone').sent_via_inbox_id).to eq(inbox_x.id)
    end

    it 'names the number picked for a reply' do
      [inbox_x, inbox_y].each do |inbox|
        Messages::MessageBuilder.new(admin, conversation, { content: "via #{inbox.name}", send_as_inbox_id: inbox.id }).perform
      end

      expect(message("via #{inbox_x.name}").sent_via_inbox_id).to eq(inbox_x.id)
      expect(message("via #{inbox_y.name}").sent_via_inbox_id).to eq(inbox_y.id)
    end

    it 'refuses a reply with no user behind it, since there is no default number' do
      reply = conversation.messages.new(account: account, inbox: conversation.inbox, message_type: :outgoing, content: 'bot reply')

      expect(reply).not_to be_valid
      expect(reply.sent_via_inbox_id).to be_nil
    end

    it 'keeps naming the number, in the same conversation, after the group is turned off in that inbox' do
      deliver(inbox_x, phone_message('OWN2', 'before turning off'))
      Whatsapp::Groups::Disable.new(contact_inbox: ContactInbox.find_by!(inbox: inbox_x, source_id: group_source_id)).perform

      expect(conversation.reload.inbox).to eq(Whatsapp::Groups::SystemInbox.find(account))
      expect(message('before turning off').sent_via_inbox_id).to eq(inbox_x.id)
    end

    it 'leaves private notes and conversations that are not a group alone' do
      note = conversation.messages.create!(account: account, inbox: conversation.inbox, message_type: :outgoing, private: true, content: 'note')
      other = create(:conversation, account: account, inbox: inbox_x)
      reply = other.messages.create!(account: account, inbox: inbox_x, message_type: :outgoing, content: 'one to one')

      expect([note.sent_via_inbox_id, reply.sent_via_inbox_id]).to eq([nil, nil])
    end
  end

  describe 'what the dashboard reads' do
    it 'names the inbox a message went out through, for an agent whose inboxes do not include it' do
      Messages::MessageBuilder.new(admin, conversation, { content: 'as Y', send_as_inbox_id: inbox_y.id }).perform
      sent = message('as Y')

      expect(sent.push_event_data[:sent_via_inbox_name]).to eq(inbox_y.name)
      json = JSON.parse(ApplicationController.render(partial: 'api/v1/models/message', formats: [:json], locals: { message: sent }))
      expect(json['sent_via_inbox_name']).to eq(inbox_y.name)
    end

    it 'lists the real inboxes the conversation is seen through, never the system inbox it is kept in (#1091)' do
      expect(conversation.inbox).to eq(Whatsapp::Groups::SystemInbox.find(account))
      expect(conversation.push_event_data[:audience_inbox_ids]).to contain_exactly(inbox_x.id, inbox_y.id)
      # The partial names them as the requester sees them (Conversations::AudienceNarrowing, #1064): all for an administrator.
      Current.user = admin
      json = JSON.parse(ApplicationController.render(partial: 'api/v1/conversations/partials/conversation', formats: [:json],
                                                     locals: { conversation: conversation }))
      expect(json['audience_inbox_ids']).to contain_exactly(inbox_x.id, inbox_y.id)
    ensure
      Current.reset
    end
  end
end

require 'rails_helper'

# A WhatsApp group is one conversation in the account (#1050): what any of the account's numbers
# writes in it lands there, resolved or not, and names the number it came from.
# One conversation per group, every number named.
describe Whatsapp::Groups::Admission do
  let(:account) { create(:account) }
  let(:token) { 'valid_token' }
  let(:owner_channel) { baileys_channel('+5511900000001', 'https://owner.baileys.test') }
  let(:member_channel) { baileys_channel('+5511900000002', 'https://member.baileys.test') }
  let(:owner_inbox) { owner_channel.inbox.tap { |inbox| inbox.update!(name: 'Vendas') } }
  let(:member_inbox) { member_channel.inbox.tap { |inbox| inbox.update!(name: 'Suporte') } }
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
    [owner_inbox, member_inbox].each { |inbox| create(:inbox_member, inbox: inbox, user: admin) }
    contact = create(:contact, account: account, identifier: group_jid, group_type: :group, name: 'Equipe')
    [owner_inbox, member_inbox].each do |inbox|
      row = ContactInbox.create!(contact: contact, inbox: inbox, source_id: group_source_id)
      Whatsapp::Groups::Enable.new(contact_inbox: row).perform
    end
    deliver(owner_inbox, participant_message('FIRST', 'oi'))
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

    it "files what a member's phone typed in it, without reopening it or opening another" do
      conversation_id = conversation.id

      expect do
        deliver(member_inbox, phone_message('PHONE1', 'typed on the member phone'))
        deliver(owner_inbox, participant_message('PHONE2', 'typed again on the member phone', phone: '5511900000002'))
      end.not_to change(Conversation, :count)

      typed = [message('typed on the member phone'), message('typed again on the member phone')]
      expect(typed).to all(have_attributes(conversation_id: conversation_id, message_type: 'outgoing', sent_via_inbox_id: member_inbox.id))
      expect(conversation.reload).to be_resolved
    end

    it "reopens the same conversation for a participant's message" do
      expect { deliver(owner_inbox, participant_message('LATER', 'outra pergunta')) }.not_to change(Conversation, :count)
      expect(message('outra pergunta').conversation).to eq(conversation)
      expect(conversation.reload).to be_open
    end
  end

  describe 'the number every outgoing message names' do
    it "names the inbox's own number for what its phone typed" do
      deliver(owner_inbox, phone_message('OWN1', 'typed on the owner phone'))

      expect(message('typed on the owner phone').sent_via_inbox_id).to eq(owner_inbox.id)
    end

    it 'names the number picked for a reply, the inbox that keeps the conversation included' do
      [owner_inbox, member_inbox].each do |inbox|
        Messages::MessageBuilder.new(admin, conversation, { content: "via #{inbox.name}", send_as_inbox_id: inbox.id }).perform
      end

      expect(message("via #{owner_inbox.name}").sent_via_inbox_id).to eq(owner_inbox.id)
      expect(message("via #{member_inbox.name}").sent_via_inbox_id).to eq(member_inbox.id)
    end

    it 'names the conversation number for a reply with no user behind it' do
      reply = conversation.messages.create!(account: account, inbox: conversation.inbox, message_type: :outgoing, content: 'bot reply')

      expect(reply.sent_via_inbox_id).to eq(owner_inbox.id)
    end

    it 'keeps naming the number after the conversation moves to another inbox' do
      deliver(owner_inbox, phone_message('OWN2', 'before the move'))
      Whatsapp::Groups::Disable.new(contact_inbox: ContactInbox.find_by!(inbox: owner_inbox, source_id: group_source_id)).perform

      expect(conversation.reload.inbox_id).to eq(member_inbox.id)
      expect(message('before the move').sent_via_inbox_id).to eq(owner_inbox.id)
    end

    it 'leaves private notes and conversations that are not a group alone' do
      note = conversation.messages.create!(account: account, inbox: conversation.inbox, message_type: :outgoing, private: true, content: 'note')
      other = create(:conversation, account: account, inbox: owner_inbox)
      reply = other.messages.create!(account: account, inbox: owner_inbox, message_type: :outgoing, content: 'one to one')

      expect([note.sent_via_inbox_id, reply.sent_via_inbox_id]).to eq([nil, nil])
    end
  end

  describe 'what the dashboard reads' do
    it 'names the inbox a message went out through, for an agent whose inboxes do not include it' do
      Messages::MessageBuilder.new(admin, conversation, { content: 'as member', send_as_inbox_id: member_inbox.id }).perform
      sent = message('as member')

      expect(sent.push_event_data[:sent_via_inbox_name]).to eq(member_inbox.name)
      json = JSON.parse(ApplicationController.render(partial: 'api/v1/models/message', formats: [:json], locals: { message: sent }))
      expect(json['sent_via_inbox_name']).to eq(member_inbox.name)
    end

    it 'lists the inboxes the conversation is seen through' do
      expect(conversation.push_event_data[:audience_inbox_ids]).to contain_exactly(owner_inbox.id, member_inbox.id)
      json = JSON.parse(ApplicationController.render(partial: 'api/v1/conversations/partials/conversation', formats: [:json],
                                                     locals: { conversation: conversation }))
      expect(json['audience_inbox_ids']).to contain_exactly(owner_inbox.id, member_inbox.id)
    end
  end
end

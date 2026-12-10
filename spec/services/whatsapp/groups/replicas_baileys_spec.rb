require 'rails_helper'

# WhatsApp group replicas (#1128): with the account switch on, a group turned on in an inbox is filed
# in that inbox's own conversation, through the real Baileys handler, and the replicas share their
# content and file (GroupMessageContent).
describe Whatsapp::Groups::Replicas do
  let(:account) { create(:account) }
  let(:token) { 'valid_token' }
  let(:channel_x) { baileys_channel('+5511900000001', 'https://x.baileys.test') }
  let(:channel_y) { baileys_channel('+5511900000002', 'https://y.baileys.test') }
  let(:inbox_x) { channel_x.inbox }
  let(:inbox_y) { channel_y.inbox }
  let(:group_jid) { ['120363000000000001', 'g.us'].join('@') }
  let(:group_source_id) { '120363000000000001' }
  let(:author_phone) { '5511912345678' }
  let(:author_lid) { '98765432' }
  let(:timestamp) { 1.minute.from_now.to_i }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    stub_request(:get, /group-invite-code/).to_return(status: 200, body: { code: 'ABC' }.to_json)
    stub_request(:get, /group-request-participants-list/).to_return(status: 200, body: [].to_json)
    stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
    stub_request(:get, /group-metadata/).to_return(status: 200, body: { data: { subject: 'Equipe', participants: [] } }.to_json)
  end

  def baileys_channel(phone, url)
    channel = create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                        received_messages: false, provider_config: { 'webhook_verify_token' => token })
    channel.update_column(:provider_config, channel.provider_config.merge('provider_url' => url)) # rubocop:disable Rails/SkipsModelValidations
    channel.reload
  end

  def deliver(inbox, *messages, event: 'messages.upsert')
    data = event == 'messages.upsert' ? { type: 'notify', messages: messages } : messages
    Whatsapp::IncomingMessageBaileysService.new(inbox: inbox, params: { webhookVerifyToken: token, event: event, data: data }).perform
  end

  def group_message(id, text: 'Oi grupo', from_me: false, author: ["#{author_lid}@lid", "#{author_phone}@s.whatsapp.net"], message: nil)
    key = { id: id, remoteJid: group_jid, fromMe: from_me }
    unless from_me
      key[:participant] = author.first
      key[:participantAlt] = author.last
    end
    { key: key, pushName: 'Autora', messageTimestamp: timestamp, message: message || { conversation: text } }
  end

  def group_contact = Contact.find_by(account: account, identifier: group_jid)
  def replica(inbox) = Conversation.find_by(account: account, contact: group_contact, inbox: inbox)

  def turn_on(inbox)
    row = ContactInbox.find_or_create_by!(inbox: inbox, source_id: group_source_id) do |ci|
      ci.contact = group_contact || create(:contact, account: account, identifier: group_jid, group_type: :group, name: 'Equipe')
    end
    Whatsapp::Groups::Enable.new(contact_inbox: row).perform
  end

  def switch(value)
    account.update!(settings: account.settings.merge('whatsapp_group_replicas' => value))
  end

  context 'with the switch off' do
    it 'files the group in the system inbox, as before' do
      turn_on(inbox_x)
      deliver(inbox_x, group_message('OFF1'))

      message = Message.find_by(source_id: 'OFF1')
      expect(message.inbox).to eq(Whatsapp::Groups::SystemInbox.find(account))
      expect(replica(inbox_x)).to be_nil
    end
  end

  context 'with the switch on' do
    before do
      switch(true)
      turn_on(inbox_x)
      turn_on(inbox_y)
    end

    it 'files the message in a replica per inbox, with its content stored once' do # rubocop:disable RSpec/MultipleExpectations
      deliver(inbox_x, group_message('M1', text: 'Bom dia'))
      deliver(inbox_y, group_message('M1', text: 'Bom dia'))

      rows = Message.where(source_id: 'M1').order(:id)
      expect(rows.map(&:inbox_id)).to eq([inbox_x.id, inbox_y.id])
      expect(rows.map { |row| row.conversation.group_type }).to all(eq('group'))
      expect(rows.map(&:group_message_content_id).uniq.size).to eq(1)
      expect(rows.map { |row| row.read_attribute(:content) }).to all(be_nil)
      expect(rows.map(&:content)).to all(eq('Bom dia'))
      expect(GroupMessageContent.where(source_id: 'M1').count).to eq(1)
      expect(rows.map { |row| row.read_attribute(:content_attributes)['external_created_at'] }).to all(be_present)
      expect(Whatsapp::Groups::SystemInbox.find(account)).to be_nil
    end

    it 'does not file again in the system inbox what a replica filed before the switch went off' do
      deliver(inbox_x, group_message('M2OFF'))
      switch(false)
      perform_enqueued_jobs(only: Whatsapp::Groups::ReplicasOffJob)

      deliver(inbox_x, group_message('M2OFF'))

      expect(Message.where(source_id: 'M2OFF').map(&:inbox)).to eq([inbox_x])
    end

    it 'applies an edit of a message a replica filed before the switch went off' do
      deliver(inbox_x, group_message('M3OFF', text: 'antes'))
      switch(false)
      perform_enqueued_jobs(only: Whatsapp::Groups::ReplicasOffJob)

      key = { id: 'M3OFF', remoteJid: group_jid, fromMe: false, participant: "#{author_lid}@lid", participantAlt: "#{author_phone}@s.whatsapp.net" }
      deliver(inbox_x, { key: key, update: { message: { editedMessage: { message: { conversation: 'depois' } } } } }, event: 'messages.update')

      expect(Message.where(source_id: 'M3OFF').map { |row| [row.inbox_id, row.content] }).to eq([[inbox_x.id, 'depois']])
    end

    it 'files a reaction to a message a replica filed before the switch went off in that replica' do
      deliver(inbox_x, group_message('M4OFF'))
      switch(false)
      perform_enqueued_jobs(only: Whatsapp::Groups::ReplicasOffJob)

      reaction = { reactionMessage: { key: { id: 'M4OFF', remoteJid: group_jid, fromMe: false }, text: '👍' } }
      deliver(inbox_x, group_message('M4REACT', message: reaction))

      reaction = Message.find_by(source_id: 'M4REACT')
      target = Message.find_by(source_id: 'M4OFF')
      expect([reaction&.inbox_id, reaction&.conversation_id]).to eq([target.inbox_id, target.conversation_id])
    end

    it 'files a delivery twice in the same replica only once' do
      deliver(inbox_x, group_message('M2'))
      deliver(inbox_x, group_message('M2'))

      expect(Message.where(source_id: 'M2').count).to eq(1)
    end

    it 'downloads a photo once and keeps it until the last replica row goes' do # rubocop:disable RSpec/MultipleExpectations
      x_media = stub_request(:get, channel_x.media_url('PIC1')).to_return(status: 200, body: 'jpeg')
      y_media = stub_request(:get, channel_y.media_url('PIC1')).to_return(status: 200, body: 'jpeg')
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      deliver(inbox_x, group_message('PIC1', message: photo))
      deliver(inbox_y, group_message('PIC1', message: photo))

      expect(x_media).to have_been_requested.once
      expect(y_media).not_to have_been_requested
      x_row, y_row = Message.where(source_id: 'PIC1').order(:id).to_a
      expect(Attachment.count).to eq(1)
      expect(y_row.attachments.map(&:id)).to eq(x_row.attachments.map(&:id))
      expect(y_row.content_attributes['is_unsupported']).to be_nil

      x_row.destroy!
      expect(y_row.reload.attachments.count).to eq(1)
      expect(Attachment.first.message_id).to eq(y_row.id)

      y_row.destroy!
      expect(Attachment.count).to eq(0)
      expect(GroupMessageContent.where(source_id: 'PIC1')).to be_empty
    end

    it 'keeps every card of a shared list of contacts' do
      card = ->(name, phone) { "BEGIN:VCARD\nVERSION:3.0\nFN:#{name}\nTEL;type=Mobile;waid=#{phone}:+#{phone}\nEND:VCARD" }
      cards = { contactsArrayMessage: { displayName: '2 contatos', contacts: [
        { displayName: 'Ana', vcard: card.call('Ana', '5511911110000') }, { displayName: 'Bia', vcard: card.call('Bia', '5511922220000') }
      ] } }

      deliver(inbox_x, group_message('CARDS1', message: cards))

      rows = Message.where(source_id: 'CARDS1').order(:id)
      expect(rows.size).to eq(2)
      expect(rows.map(&:content).uniq.size).to eq(2)
      expect(rows.map { |row| row.attachments.size }).to eq([1, 1])
    end

    it "files another number's message as an incoming row stamped with that number's inbox" do
      deliver(inbox_x, group_message('OWN1', from_me: true, text: 'Resposta'))
      deliver(inbox_y, group_message('OWN1', text: 'Resposta',
                                             author: ['11111111@lid', "#{channel_x.phone_number.delete('+')}@s.whatsapp.net"]))

      x_row = Message.find_by(source_id: 'OWN1', inbox_id: inbox_x.id)
      y_row = Message.find_by(source_id: 'OWN1', inbox_id: inbox_y.id)
      expect(x_row).to be_outgoing
      expect(y_row).to be_incoming
      expect(y_row.content_attributes[described_class::ACCOUNT_AUTHOR]).to eq(inbox_x.id)
      expect(y_row.sender).to be_a(Contact)
      expect(y_row).to be_account_echo
    end

    it "does not wake the other inbox's bot, nor count as the customer's message" do
      bot = create(:agent_bot, account: account, outgoing_url: 'https://bot.test/hook')
      create(:agent_bot_inbox, inbox: inbox_y, agent_bot: bot)
      deliver(inbox_y, group_message('C1'))
      replica(inbox_y).update!(waiting_since: nil)
      replica(inbox_y).resolved!

      expect(AgentBots::WebhookJob).not_to receive(:perform_later).with('https://bot.test/hook', hash_including(event: 'message_created'), any_args)
      deliver(inbox_y, group_message('BOT1', author: ['11111111@lid', "#{channel_x.phone_number.delete('+')}@s.whatsapp.net"]))

      conversation = replica(inbox_y).reload
      expect(conversation).to be_resolved
      expect(conversation.waiting_since).to be_nil
      expect(Message.find_by(source_id: 'BOT1', inbox_id: inbox_y.id)).to be_present
    end

    it "marks only the hearing inbox's own membership when a roster change names both numbers" do
      deliver(inbox_x, group_message('R1'))
      update = { id: group_jid, action: 'remove', author: nil,
                 participants: [{ id: '11111111@lid', phoneNumber: "#{channel_x.phone_number.delete('+')}@s.whatsapp.net" },
                                { id: '22222222@lid', phoneNumber: "#{channel_y.phone_number.delete('+')}@s.whatsapp.net" }] }

      Whatsapp::IncomingMessageBaileysService.new(inbox: inbox_x,
                                                  params: { webhookVerifyToken: token, event: 'group-participants.update', data: update }).perform

      expect(inbox_x.contact_inboxes.find_by(source_id: group_source_id)).to be_group_left
      expect(inbox_y.contact_inboxes.find_by(source_id: group_source_id)).not_to be_group_left
    end

    it 'is answered in the replica while the number is in the group, and again in the same one after it returns' do
      deliver(inbox_x, group_message('L1'))
      conversation = replica(inbox_x)
      row = conversation.contact_inbox
      expect(conversation.can_reply?).to be(true)
      expect(Whatsapp::Groups::ReplyNotice.reason_for(conversation)).to be_nil

      row.mark_group_left!
      conversation.reload
      expect(conversation.can_reply?).to be(false)
      expect(Whatsapp::Groups::ReplyNotice.reason_for(conversation)).to eq('number_left')

      row.reload.mark_group_rejoined!
      deliver(inbox_x, group_message('L2', text: 'de volta'))
      expect(Message.find_by(source_id: 'L2').conversation_id).to eq(conversation.id)
      expect(conversation.reload.can_reply?).to be(true)
    end

    it 'reads the switch again for a group it already answered about' do
      contact = create(:contact, account: account, identifier: %w[120363000000000003 g.us].join('@'), group_type: :group, name: 'Nova')
      expect(described_class.group?(contact)).to be(true)

      contact.account.update!(settings: { 'whatsapp_group_replicas' => false })
      expect(described_class.group?(contact)).to be(false)
    end

    it 'keeps groups already filed in the system inbox there' do
      switch(false)
      other_jid = %w[120363000000000002 g.us].join('@')
      old = create(:contact, account: account, identifier: other_jid, group_type: :group, name: 'Antigo')
      row = ContactInbox.create!(inbox: inbox_x, contact: old, source_id: '120363000000000002')
      Whatsapp::Groups::Enable.new(contact_inbox: row).perform
      switch(true)
      old_message = group_message('LEGACY1').tap { |raw| raw[:key][:remoteJid] = other_jid }
      deliver(inbox_x, old_message)

      expect(Message.find_by(source_id: 'LEGACY1').inbox).to eq(Whatsapp::Groups::SystemInbox.find(account))
      expect(described_class.group?(Contact.find(old.id))).to be(false)
      expect(described_class.group?(group_contact)).to be(true)
    end
  end
end

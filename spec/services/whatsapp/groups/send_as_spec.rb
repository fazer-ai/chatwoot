require 'rails_helper'

# A group's conversation is kept in the account's system inbox, which has no number: every
# outgoing message names the real inbox it leaves through, and the message stays in that one
# conversation (Whatsapp::Groups::SendAs).
describe Whatsapp::Groups::SendAs do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:agent) { agent_of(inbox_x, inbox_y) }
  let(:conversation) { group_conversation }
  let(:json) { { 'Content-Type' => 'application/json' } }

  before { group_on_in(inbox_x, inbox_y) }

  def attributes(inbox_id, user: agent, outgoing: true, thread: conversation)
    described_class.attributes_for(user: user, conversation: thread, inbox_id: inbox_id, outgoing: outgoing)
  end

  def outgoing(via:, **attrs)
    create(:message, { conversation: conversation, inbox: system_inbox, account: account, message_type: :outgoing, content: 'oi',
                       sender: agent, sent_via_inbox_id: via&.id }.merge(attrs))
  end

  describe '.attributes_for' do
    it 'records the inbox picked, for an outgoing message only' do
      expect(attributes(inbox_y.id)).to eq(sent_via_inbox_id: inbox_y.id)
      expect(attributes(inbox_x.id)).to eq(sent_via_inbox_id: inbox_x.id)
      expect(attributes(inbox_y.id, outgoing: false)).to eq({})
    end

    it 'sends as the one inbox an agent of only that inbox has, with no pick, and picks none for two' do
      expect(attributes(nil, user: agent_of(inbox_y))).to eq(sent_via_inbox_id: inbox_y.id)
      expect(attributes(nil)).to eq({})
    end

    it 'picks nothing for an agent whose one inbox the group is off in' do
      only_y = agent_of(inbox_y)
      group_off_in(inbox_y)

      expect(attributes(nil, user: only_y)).to eq({})
    end

    it 'refuses an id that is not one rather than reading a number out of it' do
      expect { attributes("#{inbox_x.id}x") }.to raise_error(described_class::NotAllowed)
      [false, [], ' '].each { |value| expect { attributes(value) }.to raise_error(described_class::NotAllowed) }
      expect(attributes('')).to eq({})
    end

    it 'records nothing for a conversation outside the system inbox' do
      api_inbox = create(:inbox, account: account)
      api_thread = create(:conversation, account: account, inbox: api_inbox, contact: group_contact, group_type: :group)

      expect(attributes(inbox_y.id, thread: api_thread)).to eq({})
    end
  end

  describe '.allowed?' do
    it 'allows an inbox the group is on in, still in it, that the person has access to' do
      expect(described_class.allowed?(actor: agent, conversation: conversation, inbox: inbox_y)).to be(true)
    end

    it 'refuses an inbox whose number is not in the group' do
      outsider = groups_baileys_channel('+5511900000009', 'https://outsider.baileys.test').inbox
      create(:inbox_member, user: agent, inbox: outsider)

      expect(described_class.allowed?(actor: agent, conversation: conversation, inbox: outsider)).to be(false)
    end

    it 'refuses an inbox the group is off in, and one whose number left it' do
      group_off_in(inbox_y)
      row_in(inbox_x).mark_group_left!

      expect(described_class.allowed?(actor: agent, conversation: conversation, inbox: inbox_y)).to be(false)
      expect(described_class.allowed?(actor: agent, conversation: conversation, inbox: inbox_x)).to be(false)
    end

    it 'refuses an inbox the person has no access to, and anyone who is not a person' do
      expect(described_class.allowed?(actor: agent_of(inbox_x), conversation: conversation, inbox: inbox_y)).to be(false)
      expect(described_class.allowed?(actor: nil, conversation: conversation, inbox: inbox_y)).to be(false)
      expect(described_class.allowed?(actor: create(:agent_bot), conversation: conversation, inbox: inbox_y)).to be(false)
    end

    it 'refuses the system inbox, which has no number' do
      admin = create(:user, account: account, role: :administrator)
      expect(described_class.allowed?(actor: admin, conversation: conversation, inbox: system_inbox)).to be(false)
    end

    # The check on the system inbox itself, not only the membership, provider and access checks
    # after it: with a stray member row, its group row marked on and a channel answering as a group
    # member, it still sends nothing.
    it 'refuses the system inbox on its own, whatever its rows and channel say' do
      stray = agent_of(inbox_x)
      InboxMember.new(user: stray, inbox: system_inbox).save!(validate: false)
      system_inbox.contact_inboxes.find_by!(contact: group_contact).update_columns(group_enabled: true, group_left_at: nil) # rubocop:disable Rails/SkipsModelValidations
      allow(described_class).to receive(:sends_as?).and_return(true)

      expect(described_class.allowed?(actor: stray, conversation: conversation, inbox: system_inbox)).to be(false)
    end

    it 'refuses an inbox whose provider takes no part in groups' do
      channel_y.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations
      expect(described_class.allowed?(actor: agent, conversation: conversation, inbox: inbox_y.reload)).to be(false)
    end
  end

  describe 'sending' do
    let(:message) { outgoing(via: inbox_y) }

    it "goes out through the named inbox's number and stays in the group's conversation" do
      sent = stub_request(:post, %r{y\.baileys\.test/connections/\+?5511900000002/send-message})
             .to_return(status: 200, body: { data: { key: { id: 'SENTAS1' } } }.to_json, headers: json)
      other = stub_request(:post, %r{x\.baileys\.test/.*/send-message})

      Whatsapp::SendOnWhatsappService.new(message: message).perform

      expect(sent).to have_been_made.once
      expect(other).not_to have_been_made
      expect(message.reload.source_id).to eq('SENTAS1')
      expect(message.conversation).to eq(conversation)
    end

    # A group contact can carry a phone number too; the reply still goes to the group, never
    # to a private chat with that number.
    it 'sends to the group JID even when the group contact has a phone number' do
      group_contact.update_columns(phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      to_group = stub_request(:post, %r{y\.baileys\.test/connections/\+?5511900000002/send-message})
                 .with { |request| request.body.include?(group_jid) }
                 .to_return(status: 200, body: { data: { key: { id: 'SENTAS8' } } }.to_json, headers: json)

      Whatsapp::SendOnWhatsappService.new(message: message).perform

      expect(to_group).to have_been_made.once
      expect(a_request(:post, /send-message/).with { |request| request.body.include?('5511977776666@s.whatsapp.net') }).not_to have_been_made
    end

    # The contact's fields are editable; the group is the conversation's membership.
    it "sends to the group JID of the conversation's membership even when the contact's identifier was cleared" do
      message.conversation.contact.update_columns(identifier: nil, phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      to_group = stub_request(:post, %r{y\.baileys\.test/connections/\+?5511900000002/send-message})
                 .with { |request| request.body.include?(group_jid) }
                 .to_return(status: 200, body: { data: { key: { id: 'SENTAS9' } } }.to_json, headers: json)

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(to_group).to have_been_made.once
    end

    it 'fails, sending nothing, when the membership holds a phone instead of the group id' do
      message.conversation.contact_inbox.update_columns(source_id: '5511977776666') # rubocop:disable Rails/SkipsModelValidations
      sent = stub_request(:post, /send-message/)

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(sent).not_to have_been_made
      expect(message.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.group_address_unknown'))
    end

    it "fails, sending nothing, when the membership holds another group's id" do
      create(:contact, account: account, identifier: ['120363000000000092', 'g.us'].join('@'), group_type: :group)
      message.conversation.contact_inbox.update_columns(source_id: '120363000000000092') # rubocop:disable Rails/SkipsModelValidations
      sent = stub_request(:post, /send-message/)

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(sent).not_to have_been_made
      expect(message.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.group_address_unknown'))
    end

    it 'fails, sending nothing, when the named inbox moved to a provider that takes no part in groups' do
      message
      channel_y.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations
      sent = stub_request(:any, /.*/)

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(sent).not_to have_been_made
      expect(message.reload).to be_failed
    end

    it "revokes in the group of the conversation's membership even when the contact's identifier was cleared" do
      message.update_columns(source_id: 'SENTAS10') # rubocop:disable Rails/SkipsModelValidations
      message.conversation.contact.update_columns(identifier: nil, phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      revoke = stub_request(:any, /y\.baileys\.test/).with { |request| request.body.to_s.include?(group_jid) }
                                                     .to_return(status: 200, body: {}.to_json, headers: json)

      Messages::DeleteOnChannelJob.perform_now(message.id)

      expect(revoke).to have_been_made.at_least_once
    end

    it 'fails, sending nothing, when the number left the group while the send was queued' do
      message
      row_in(inbox_y).mark_group_left!

      Whatsapp::SendOnWhatsappService.new(message: message).perform

      expect(a_request(:post, /send-message/)).not_to have_been_made
      expect(message.reload).to be_failed
      expect(message.external_error).to eq(I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
    end

    it 'fails, sending nothing, when the inbox it was sent as was deleted while the send was queued' do
      message
      stub_request(:delete, %r{y\.baileys\.test/connections})
      inbox_y.destroy!

      expect { Whatsapp::SendOnWhatsappService.new(message: message.reload).perform }.not_to raise_error

      expect(a_request(:post, /send-message/)).not_to have_been_made
      expect(message.reload).to be_failed
    end

    it 'sends nothing once groups are switched off' do
      message
      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') { Whatsapp::SendOnWhatsappService.new(message: message).perform }

      expect(a_request(:post, /baileys\.test/)).not_to have_been_made
    end

    it "revokes through the named inbox's number only" do
      message.update_columns(source_id: 'SENTAS2') # rubocop:disable Rails/SkipsModelValidations
      revoke = stub_request(:any, /y\.baileys\.test/).to_return(status: 200, body: {}.to_json, headers: json)
      other = stub_request(:any, /x\.baileys\.test/)

      Messages::DeleteOnChannelJob.perform_now(message.id)

      expect(revoke).to have_been_made.at_least_once
      expect(other).not_to have_been_made
    end

    # Left while the send waited on the channel's lock, after the check before it passed.
    it 'reads the membership again once the send lock is held' do
      service = Whatsapp::SendOnWhatsappService.new(message: message)
      allow(service).to receive(:with_baileys_channel_lock_on_outgoing_message).and_wrap_original do |original, *args, &block|
        row_in(inbox_y).mark_group_left!
        original.call(*args, &block)
      end

      service.perform

      expect(a_request(:post, /send-message/)).not_to have_been_made
      expect(message.reload).to be_failed
    end

    # An echo confirmed an earlier attempt while this one waited: the refusal does not fail it.
    it 'leaves a message an echo confirmed meanwhile as it is' do
      service = Whatsapp::SendOnWhatsappService.new(message: message)
      allow(service).to receive(:with_baileys_channel_lock_on_outgoing_message).and_wrap_original do |original, *args, &block|
        row_in(inbox_y).mark_group_left!
        message.update_columns(source_id: 'SENTAS0', status: Message.statuses[:delivered]) # rubocop:disable Rails/SkipsModelValidations
        original.call(*args, &block)
      end

      service.perform

      expect(message.reload).to be_delivered
    end
  end

  # The reply sent through Y comes back twice: on Y as its own phone's message, and on X as Y's.
  # Both arrive possibly before the send stored the id.
  describe 'the echo' do
    let!(:sent) { outgoing(via: inbox_y, content_attributes: { pending_source_id: 'SENDAS1' }) }
    let(:y_author) { ["#{channel_y.phone_number.delete('+')}@s.whatsapp.net", nil] }

    it "is matched on the sending inbox's own delivery, filling the id the send had not stored" do
      expect { deliver(inbox_y, group_message('SENDAS1', from_me: true)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('SENDAS1')
    end

    # A retry reserves a fresh id on the original row, which can be days old.
    it "is matched on the other inbox's delivery for an old row a retry reserved a fresh id on" do
      sent.update_columns(created_at: 3.days.ago) # rubocop:disable Rails/SkipsModelValidations

      expect { deliver(inbox_x, group_message('SENDAS1', author: y_author)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('SENDAS1')
    end

    it "is matched on the other inbox's delivery even after the sending number left the group" do
      row_in(inbox_y).mark_group_left!

      expect { deliver(inbox_x, group_message('SENDAS1', author: y_author)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('SENDAS1')
    end
  end

  # Its ticks come to the number that sent it; on the other inbox it is a member's message.
  describe 'receipts' do
    let!(:sent) { outgoing(via: inbox_y, source_id: 'SENDAS7', status: :sent) }

    it 'moves the reply forward on the number that sent it' do
      deliver_update(inbox_y, { key: { id: 'SENDAS7', remoteJid: group_jid, fromMe: true }, update: { status: 3 } })

      expect(sent.reload.status).to eq('delivered')
    end

    it "ignores the other number's phone reading it" do
      deliver_update(inbox_x, { key: { id: 'SENDAS7', remoteJid: group_jid, fromMe: false }, update: { status: 4 } })

      expect(sent.reload.status).to eq('sent')
    end
  end
end

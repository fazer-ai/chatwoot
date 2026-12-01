require 'rails_helper'

# A group's conversation lives in its owner; a member inbox with the reply role can also send
# there, through its own number, and the message stays in the owner's conversation
# (Whatsapp::Groups::SendAs).
describe Whatsapp::Groups::SendAs do
  let(:account) { create(:account) }
  let(:token) { 'valid_token' }
  let(:owner_channel) { baileys_channel('+5511900000001', 'https://owner.baileys.test') }
  let(:member_channel) { baileys_channel('+5511900000002', 'https://member.baileys.test') }
  let(:owner_inbox) { owner_channel.inbox }
  let(:member_inbox) { member_channel.inbox }
  let(:group_jid) { ['120363000000000001', 'g.us'].join('@') }
  let(:group_source_id) { '120363000000000001' }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:conversation) { owner_inbox.conversations.find_by!(contact: group_contact) }
  let(:member_row) { member_inbox.contact_inboxes.find_by!(source_id: group_source_id) }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    stub_request(:get, /group-invite-code/).to_return(status: 200, body: { code: 'ABC' }.to_json)
    stub_request(:get, /group-request-participants-list/).to_return(status: 200, body: [].to_json)
    stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
    stub_request(:get, /group-metadata/).to_return(status: 200, body: { data: { subject: 'Equipe', participants: [] } }.to_json)
    deliver(owner_inbox, group_message('SEED1'))
    Whatsapp::Groups::OwnerChange.new(contact_inbox: owner_inbox.contact_inboxes.find_by!(source_id: group_source_id)).perform
    deliver(member_inbox, group_message('SEED2'))
    create(:inbox_member, user: agent, inbox: owner_inbox)
    create(:inbox_member, user: agent, inbox: member_inbox)
  end

  def baileys_channel(phone, url)
    channel = create(:channel_whatsapp, account: account, phone_number: phone, provider: 'baileys', validate_provider_config: false,
                                        received_messages: false, provider_config: { 'webhook_verify_token' => token })
    channel.update_column(:provider_config, channel.provider_config.merge('provider_url' => url)) # rubocop:disable Rails/SkipsModelValidations
    channel.reload
  end

  def deliver(inbox, *messages)
    Whatsapp::IncomingMessageBaileysService.new(
      inbox: inbox, params: { webhookVerifyToken: token, event: 'messages.upsert', data: { type: 'notify', messages: messages } }
    ).perform
  end

  def group_message(id, from_me: false, author: ['98765432@lid', '5511912345678@s.whatsapp.net'])
    key = { id: id, remoteJid: group_jid, fromMe: from_me }
    unless from_me
      key[:participant] = author.first
      key[:participantAlt] = author.last
    end
    { key: key, pushName: 'Autora', messageTimestamp: 1.minute.from_now.to_i, message: { conversation: 'oi' } }
  end

  def group_contact = Contact.find_by(account: account, identifier: group_jid)

  def attributes(inbox_id, user: agent, outgoing: true, thread: conversation)
    described_class.attributes_for(user: user, conversation: thread, inbox_id: inbox_id, outgoing: outgoing)
  end

  describe '.attributes_for' do
    it "records a reply inbox the sender is a member of, and nothing for the owner's own number" do
      Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).enable!

      expect(attributes(member_inbox.id)).to eq(sent_via_inbox_id: member_inbox.id)
      expect(attributes(owner_inbox.id)).to eq({})
      expect(attributes(member_inbox.id, outgoing: false)).to eq({})
    end

    it 'refuses a member inbox that is not set to reply' do
      expect { attributes(member_inbox.id) }.to raise_error(described_class::NotAllowed)
    end

    it 'refuses a reply inbox the sender has no access to' do
      Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).enable!
      outsider = create(:user, account: account, role: :agent)
      create(:inbox_member, user: outsider, inbox: owner_inbox)

      expect { attributes(member_inbox.id, user: outsider) }.to raise_error(described_class::NotAllowed)
    end

    it 'refuses an id that is not one rather than reading a number out of it' do
      Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).enable!

      expect { attributes("#{owner_inbox.id}x") }.to raise_error(described_class::NotAllowed)
      [false, [], ' '].each { |value| expect { attributes(value) }.to raise_error(described_class::NotAllowed) }
      expect(attributes('')).to eq({})
    end

    # Admission.replies_through? says yes to any conversation that is not a WhatsApp group thread.
    it "refuses a thread of the group outside the owner inbox's WhatsApp channel" do
      Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).enable!
      api_inbox = create(:inbox, account: account)
      create(:inbox_member, user: agent, inbox: api_inbox)
      api_thread = create(:conversation, account: account, inbox: api_inbox, contact: group_contact, group_type: :group)

      expect { attributes(member_inbox.id, thread: api_thread) }.to raise_error(described_class::NotAllowed)
    end

    # A thread of the group left in a previous owner is closed for sending, through any number.
    it "refuses outside the owner's conversation" do
      third_channel = baileys_channel('+5511900000003', 'https://third.baileys.test')
      deliver(third_channel.inbox, group_message('SEED3'))
      create(:inbox_member, user: agent, inbox: third_channel.inbox)
      Whatsapp::Groups::ReplyRole.new(contact_inbox: third_channel.inbox.contact_inboxes.find_by!(source_id: group_source_id)).enable!
      stray = create(:conversation, account: account, inbox: member_inbox, contact: group_contact, contact_inbox: member_row, group_type: :group)

      expect { attributes(third_channel.inbox.id, thread: stray) }.to raise_error(described_class::NotAllowed)
      expect(attributes(third_channel.inbox.id)).to eq(sent_via_inbox_id: third_channel.inbox.id)
    end
  end

  describe 'sending' do
    let(:message) do
      create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                       sent_via_inbox_id: member_inbox.id)
    end

    before { Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).enable! }

    it "goes out through the reply inbox's number and stays in the owner's conversation" do
      sent = stub_request(:post, %r{member\.baileys\.test/connections/\+?5511900000002/send-message})
             .to_return(status: 200, body: { data: { key: { id: 'SENTAS1' } } }.to_json, headers: { 'Content-Type' => 'application/json' })
      owner_send = stub_request(:post, %r{owner\.baileys\.test/.*/send-message})

      Whatsapp::SendOnWhatsappService.new(message: message).perform

      expect(sent).to have_been_made.once
      expect(owner_send).not_to have_been_made
      expect(message.reload.source_id).to eq('SENTAS1')
      expect(message.conversation).to eq(conversation)
    end

    # A group contact can carry a phone number too; the reply still goes to the group, never
    # to a private chat with that number.
    it 'sends to the group JID even when the group contact has a phone number' do
      group_contact.update_columns(phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      to_group = stub_request(:post, %r{member\.baileys\.test/connections/\+?5511900000002/send-message})
                 .with { |request| request.body.include?(group_jid) }
                 .to_return(status: 200, body: { data: { key: { id: 'SENTAS8' } } }.to_json, headers: { 'Content-Type' => 'application/json' })

      Whatsapp::SendOnWhatsappService.new(message: message).perform

      expect(to_group).to have_been_made.once
      expect(a_request(:post, /send-message/).with { |request| request.body.include?('5511977776666@s.whatsapp.net') }).not_to have_been_made
    end

    # The contact's fields are editable; the group is the conversation's membership.
    it "sends to the group JID of the conversation's membership even when the contact's identifier was cleared" do
      message.conversation.contact.update_columns(identifier: nil, phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      to_group = stub_request(:post, %r{member\.baileys\.test/connections/\+?5511900000002/send-message})
                 .with { |request| request.body.include?(group_jid) }
                 .to_return(status: 200, body: { data: { key: { id: 'SENTAS9' } } }.to_json, headers: { 'Content-Type' => 'application/json' })

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(to_group).to have_been_made.once
    end

    # A membership an API request made before only the provider could, under the contact's phone.
    it 'fails, sending nothing, when the membership holds a phone instead of the group id' do
      message.conversation.contact_inbox.update_columns(source_id: '5511977776666') # rubocop:disable Rails/SkipsModelValidations
      sent = stub_request(:post, /send-message/)

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(sent).not_to have_been_made
      expect(message.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.group_address_unknown'))
    end

    # Cloud takes no part in groups: its contact inbox could only point at a phone.
    it 'fails, sending nothing, a group message in an inbox whose provider takes no part in groups' do
      owner_channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations
      sent = stub_request(:any, /.*/)
      plain = create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi')

      Whatsapp::SendOnWhatsappService.new(message: plain).perform

      expect(sent).not_to have_been_made
      expect(plain.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.group_provider_unsupported'))
    end

    it "fails, sending nothing, when the membership holds another group's id" do
      create(:contact, account: account, identifier: ['120363000000000092', 'g.us'].join('@'), group_type: :group)
      message.conversation.contact_inbox.update_columns(source_id: '120363000000000092') # rubocop:disable Rails/SkipsModelValidations
      sent = stub_request(:post, /send-message/)

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(sent).not_to have_been_made
      expect(message.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.group_address_unknown'))
    end

    it "revokes in the group of the conversation's membership even when the contact's identifier was cleared" do
      message.update!(source_id: 'SENTAS10')
      message.conversation.contact.update_columns(identifier: nil, phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      revoke = stub_request(:any, /member\.baileys\.test/).with { |request| request.body.to_s.include?(group_jid) }
                                                          .to_return(status: 200, body: {}.to_json, headers: { 'Content-Type' => 'application/json' })

      Messages::DeleteOnChannelJob.perform_now(message.id)

      expect(revoke).to have_been_made.at_least_once
    end

    it 'fails, sending nothing, when the inbox stopped being a reply inbox while the send was queued' do
      message
      Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).disable!

      Whatsapp::SendOnWhatsappService.new(message: message).perform

      expect(a_request(:post, /send-message/)).not_to have_been_made
      expect(message.reload).to be_failed
      expect(message.external_error).to eq(I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
    end

    it 'fails, sending nothing, when the inbox it was sent as was deleted while the send was queued' do
      message
      stub_request(:delete, %r{member\.baileys\.test/connections})
      member_inbox.destroy!

      expect { Whatsapp::SendOnWhatsappService.new(message: message.reload).perform }.not_to raise_error

      expect(a_request(:post, /send-message/)).not_to have_been_made
      expect(message.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
    end

    it 'sends nothing through the other number once groups are switched off' do
      message
      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') { Whatsapp::SendOnWhatsappService.new(message: message).perform }

      expect(a_request(:post, /member\.baileys\.test/)).not_to have_been_made
    end

    it "revokes through the reply inbox's number" do
      message.update!(source_id: 'SENTAS2')
      revoke = stub_request(:any, /member\.baileys\.test/).to_return(status: 200, body: {}.to_json, headers: { 'Content-Type' => 'application/json' })
      owner_revoke = stub_request(:any, /owner\.baileys\.test/)

      Messages::DeleteOnChannelJob.perform_now(message.id)

      expect(revoke).to have_been_made.at_least_once
      expect(owner_revoke).not_to have_been_made
    end

    # Taken away while the send waited on the channel's lock, after the check before it passed.
    it 'reads the role again once the send lock is held' do
      service = Whatsapp::SendOnWhatsappService.new(message: message)
      allow(service).to receive(:with_baileys_channel_lock_on_outgoing_message).and_wrap_original do |original, *args, &block|
        Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).disable!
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
        Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).disable!
        message.update_columns(source_id: 'SENTAS0', status: Message.statuses[:delivered]) # rubocop:disable Rails/SkipsModelValidations
        original.call(*args, &block)
      end

      service.perform

      expect(message.reload).to be_delivered
    end
  end

  # The reply sent as the member comes back twice: on the member as its own phone's message, and
  # on the owner as that member's. Both arrive possibly before the send stored the id.
  describe 'the echo' do
    let!(:sent) do
      create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                       sent_via_inbox_id: member_inbox.id, content_attributes: { pending_source_id: 'SENDAS1' })
    end

    before { Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).enable! }

    it "is matched on the member inbox's own delivery, filling the id the send had not stored" do
      expect { deliver(member_inbox, group_message('SENDAS1', from_me: true)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('SENDAS1')
    end

    # A retry reserves a fresh id on the original row, which can be days old.
    it "is matched on the owner's delivery for an old row a retry reserved a fresh id on" do
      sent.update_columns(created_at: 3.days.ago) # rubocop:disable Rails/SkipsModelValidations
      member_digits = member_channel.phone_number.delete('+')

      expect { deliver(owner_inbox, group_message('SENDAS1', author: ["#{member_digits}@s.whatsapp.net", nil])) }
        .not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('SENDAS1')
    end

    it "is matched on the owner's delivery, where it reads as the member's message, even after the role was taken away" do
      Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).disable!
      member_digits = member_channel.phone_number.delete('+')

      expect { deliver(owner_inbox, group_message('SENDAS1', author: ["#{member_digits}@s.whatsapp.net", nil])) }
        .not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('SENDAS1')
    end
  end

  # Its ticks come to the number that sent it; on the owner it is a member's message.
  describe 'receipts' do
    let!(:sent) do
      create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                       sent_via_inbox_id: member_inbox.id, source_id: 'SENDAS7', status: :sent)
    end

    before { Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).enable! }

    def status_update(inbox, status, from_me:)
      Whatsapp::IncomingMessageBaileysService.new(
        inbox: inbox, params: { webhookVerifyToken: token, event: 'messages.update',
                                data: [{ key: { id: 'SENDAS7', remoteJid: group_jid, fromMe: from_me }, update: { status: status } }] }
      ).perform
    end

    it 'moves the reply forward on the number that sent it' do
      status_update(member_inbox, 3, from_me: true)

      expect(sent.reload.status).to eq('delivered')
    end

    it "ignores the owner's phone reading it" do
      status_update(owner_inbox, 4, from_me: false)

      expect(sent.reload.status).to eq('sent')
    end
  end
end

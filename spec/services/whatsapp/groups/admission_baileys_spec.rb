require 'rails_helper'

# A group's messages are kept once it is on in an inbox, in its one conversation in the account's
# system inbox, fed by every inbox whose number is in the group (Whatsapp::Groups::Admission).
# Through the real Baileys handler.
describe Whatsapp::Groups::Admission do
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

  # The factory points every Baileys channel at one provider address; each inbox gets its
  # own here, so a download can be told apart by the inbox that made it.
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

  # `author` is the participant's address and its alternate, as a LID-addressed group carries them.
  def group_message(id, text: 'Oi grupo', from_me: false, author: ["#{author_lid}@lid", "#{author_phone}@s.whatsapp.net"], message: nil)
    key = { id: id, remoteJid: group_jid, fromMe: from_me }
    unless from_me
      key[:participant] = author.first
      key[:participantAlt] = author.last
    end
    { key: key, pushName: 'Autora', messageTimestamp: timestamp, message: message || { conversation: text } }
  end

  def group_contact = Contact.find_by(account: account, identifier: group_jid)

  def system_inbox = Whatsapp::Groups::SystemInbox.find(account)
  def group_conversation = Conversation.find_by(account: account, contact: group_contact, group_type: :group)
  def admin = @admin ||= create(:user, account: account, role: :administrator)

  def turn_on(inbox)
    row = ContactInbox.find_or_create_by!(inbox: inbox, source_id: group_source_id) do |ci|
      ci.contact = group_contact || create(:contact, account: account, identifier: group_jid, group_type: :group, name: 'Equipe')
    end
    Whatsapp::Groups::Enable.new(contact_inbox: row).perform
  end

  context 'when the group is on in no inbox' do
    it 'files nothing and records that the inbox is in the group' do
      expect { deliver(inbox_y, group_message('HID1')) }
        .to not_change(Conversation, :count).and not_change(Message, :count)

      row = inbox_y.contact_inboxes.find_by(source_id: group_source_id)
      expect(row).not_to be_group_enabled
      expect(system_inbox).to be_nil
      expect(row.group_last_activity_at).to be_present
      expect(Contact.where(account: account, phone_number: "+#{author_phone}")).to be_empty
    end

    it "files no participant from a roster change, and records the inbox's own departure" do
      deliver(inbox_y, group_message('HID3'))
      update = { id: group_jid, action: 'remove', author: nil,
                 participants: [{ id: '11111111@lid', phoneNumber: '5511911111111@s.whatsapp.net' },
                                { id: '22222222@lid', phoneNumber: "#{channel_y.phone_number.delete('+')}@s.whatsapp.net" }] }

      service = Whatsapp::IncomingMessageBaileysService.new(inbox: inbox_y,
                                                            params: { webhookVerifyToken: token, event: 'group-participants.update', data: update })

      expect { service.perform }.not_to change(Contact, :count)
      expect(inbox_y.contact_inboxes.find_by(source_id: group_source_id)).to be_group_left
    end

    # X keeps the group, so the update takes the path that files participants: Y's own add still
    # brings Y back.
    it 'records the rejoin of a number while another inbox keeps the group' do
      deliver(inbox_x, group_message('KEEP1'))
      deliver(inbox_y, group_message('KEEP2'))
      turn_on(inbox_x)
      turn_on(inbox_y)
      row = inbox_y.contact_inboxes.find_by(source_id: group_source_id)
      row.mark_group_left!
      participants = [{ id: '22222222@lid', phoneNumber: "#{channel_y.phone_number.delete('+')}@s.whatsapp.net" }]
      update = { id: group_jid, action: 'add', author: nil, participants: participants }
      # The add carries no time: the group read through Y's own connection confirms it (Whatsapp::Groups::ConfirmReturnJob).
      stub_request(:get, %r{connections/(%2B|\+)#{channel_y.phone_number.delete('+')}/group-metadata})
        .to_return(status: 200, body: { subject: 'Equipe', participants: participants }.to_json)

      Whatsapp::IncomingMessageBaileysService.new(inbox: inbox_y,
                                                  params: { webhookVerifyToken: token, event: 'group-participants.update', data: update }).perform
      perform_enqueued_jobs(only: Whatsapp::Groups::ConfirmReturnJob)

      expect(row.reload).not_to be_group_left
    end

    it 'files no one from a join request' do
      deliver(inbox_y, group_message('HID4'))
      request = { key: { id: 'REQ1', remoteJid: group_jid, fromMe: false, participant: "#{author_lid}@lid" }, messageTimestamp: timestamp,
                  messageStubType: 'GROUP_MEMBERSHIP_JOIN_APPROVAL_REQUEST_NON_ADMIN_ADD',
                  messageStubParameters: [{ lid: "#{author_lid}@lid", pn: "#{author_phone}@s.whatsapp.net" }.to_json, 'created'] }

      expect { deliver(inbox_y, request) }.not_to change(Contact, :count)
      expect(group_contact.reload.additional_attributes['pending_join_requests']).to be_blank
    end

    # Another inbox meets the group, off everywhere, through a photo: it records that it is in
    # the group and fetches nothing.
    it 'records a first photo through another number without fetching it' do
      deliver(inbox_y, group_message('HID11'))
      third_channel = baileys_channel('+5511900000003', 'https://third.baileys.test')
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      expect { deliver(third_channel.inbox, group_message('HIDPIC', message: photo)) }.not_to change(Message, :count)

      expect(third_channel.inbox.contact_inboxes.find_by(source_id: group_source_id)).not_to be_group_enabled
      expect(a_request(:get, /media/)).not_to have_been_made
    end

    it 'downloads no media for it' do
      deliver(inbox_y, group_message('HID2', message: { imageMessage: { mimetype: 'image/jpeg', url: 'https://x/y' } }))

      expect(a_request(:get, /media/)).not_to have_been_made
    end

    # Turned off everywhere, the conversation stays in the system inbox and neither files nor replies.
    it 'files nothing and cannot reply once the group is off in every inbox' do
      deliver(inbox_y, group_message('HID8'))
      turn_on(inbox_y)
      deliver(inbox_y, group_message('OPEN8'))
      thread = group_conversation
      Whatsapp::Groups::Disable.everywhere(group_contact)

      expect(thread.reload.can_reply?).to be(false)
      expect(thread.group_disabled?).to be(true)
      expect(thread.reload).to be_open
      expect(thread.inbox).to eq(system_inbox)
      expect { deliver(inbox_y, group_message('AFTER3')) }.not_to change(Message, :count)
    end
  end

  context 'when the group is on in the delivering inbox' do
    before { turn_on(inbox_x) }

    it 'opens the conversation in the system inbox with the first message kept, not in the inbox' do
      expect { deliver(inbox_x, group_message('OWN1')) }.to change(Conversation, :count).by(1)

      message = Message.find_by(source_id: 'OWN1')
      expect(message.conversation.contact).to eq(group_contact)
      expect(message.conversation.inbox).to eq(system_inbox)
      expect(message.conversation.contact_inbox).to eq(Whatsapp::Groups::SystemInbox.row_for(group_contact))
      expect(message.content_attributes[Whatsapp::Groups::Admission::DELIVERED_BY]).to eq(inbox_x.id)
      expect(inbox_x.conversations).to be_empty
    end
  end

  context 'when the group is on in another inbox only' do
    before do
      deliver(inbox_y, group_message('SEEN'))
      turn_on(inbox_x)
    end

    it "files the message in the group's conversation in the system inbox and nowhere else" do
      expect { deliver(inbox_y, group_message('REL1')) }.to change(Message, :count).by(1)

      message = Message.find_by(source_id: 'REL1')
      expect(message.inbox).to eq(system_inbox)
      expect(message.conversation.inbox).to eq(system_inbox)
      expect(message).to be_incoming
      expect(message.sender.phone_number).to eq("+#{author_phone}")
      expect(inbox_y.conversations).to be_empty
      expect(inbox_x.conversations).to be_empty
    end

    it 'files a message delivered by both inboxes once' do
      deliver(inbox_y, group_message('TWICE'))
      deliver(inbox_x, group_message('TWICE'))
      deliver(inbox_y, group_message('TWICE'))

      expect(Message.where(source_id: 'TWICE').count).to eq(1)
    end

    it 'downloads the media once, through the inbox that delivered it' do
      y_media = stub_request(:get, channel_y.media_url('PIC1')).to_return(status: 200, body: 'jpeg')
      x_media = stub_request(:get, channel_x.media_url('PIC1')).to_return(status: 200, body: 'jpeg')
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      deliver(inbox_y, group_message('PIC1', message: photo))
      deliver(inbox_x, group_message('PIC1', message: photo))

      expect(y_media).to have_been_requested.once
      expect(x_media).not_to have_been_requested
      expect(Message.find_by(source_id: 'PIC1').attachments.count).to eq(1)
    end

    # The group's lock is held for as long as the filing takes, and a large file would hold it
    # past its lease: the delivering inbox fetches the file before taking it.
    it "fetches the media before taking the group's lock" do
      stub_request(:get, channel_x.media_url('PIC2')).to_return(status: 200, body: 'jpeg')
      inside_lock = false
      allow(Whatsapp::Groups::SystemInbox).to receive(:under_group_lock).and_wrap_original do |original, *args, **kwargs, &block|
        original.call(*args, **kwargs) do
          inside_lock = true
          block.call
        ensure
          inside_lock = false
        end
      end
      fetched_inside_lock = []
      stub_request(:get, channel_y.media_url('PIC2')).to_return do
        fetched_inside_lock << inside_lock
        { status: 200, body: 'jpeg' }
      end
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      deliver(inbox_y, group_message('PIC2', message: photo))

      expect(fetched_inside_lock).to eq([false])
      expect(Message.find_by(source_id: 'PIC2').attachments.count).to eq(1)
    end

    # The third inbox has not recorded the group yet: its first delivery is a photo.
    it 'fetches the media of a first delivery through a number that had not seen the group' do
      third_channel = baileys_channel('+5511900000003', 'https://third.baileys.test')
      third_media = stub_request(:get, third_channel.media_url('PIC4')).to_return(status: 200, body: 'jpeg')
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      deliver(third_channel.inbox, group_message('PIC4', message: photo))

      expect(third_media).to have_been_requested.once
      message = Message.find_by(source_id: 'PIC4')
      expect(message.inbox).to eq(system_inbox)
      expect(message.attachments.count).to eq(1)
    end

    it 'fetches the media of the inbox the group is on in before taking the chat lock' do
      inside_lock = false
      allow(Whatsapp::Session::Inbound::Locks).to receive(:with_chat_lock).and_wrap_original do |original, *args, **kwargs, &block|
        original.call(*args, **kwargs) do
          inside_lock = true
          block.call
        ensure
          inside_lock = false
        end
      end
      fetched_inside_lock = []
      stub_request(:get, channel_x.media_url('PIC3')).to_return do
        fetched_inside_lock << inside_lock
        { status: 200, body: 'jpeg' }
      end
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      deliver(inbox_x, group_message('PIC3', message: photo))

      expect(fetched_inside_lock).to eq([false])
      expect(Message.find_by(source_id: 'PIC3').attachments.count).to eq(1)
    end

    it "files what Y's phone typed as sent through Y's number, though the group is off in Y" do
      deliver(inbox_y, group_message('MINE', from_me: true))

      message = Message.find_by(source_id: 'MINE')
      expect(message).to be_outgoing
      expect(message.inbox).to eq(system_inbox)
      expect(message.sender).to be_nil
      expect(message.sent_via_inbox_id).to eq(inbox_y.id)
    end

    it "files what Y's number wrote, delivered by X, as sent through Y's number" do
      y_digits = channel_y.phone_number.delete('+')
      deliver(inbox_x, group_message('BYMEMBER', author: ["#{y_digits}@s.whatsapp.net", nil]))

      message = Message.find_by(source_id: 'BYMEMBER')
      expect(message).to be_outgoing
      expect(message.sender).to be_nil
      expect(message.sent_via_inbox_id).to eq(inbox_y.id)
      expect(message.conversation.reload).to be_open
    end

    it "files what X's number wrote, delivered by Y, as sent through X's number" do
      x_digits = channel_x.phone_number.delete('+')
      deliver(inbox_y, group_message('BYOWNER', author: ["#{x_digits}@s.whatsapp.net", nil]))

      message = Message.find_by(source_id: 'BYOWNER')
      expect(message).to be_outgoing
      expect(message.sender).to be_nil
      expect(message.sent_via_inbox_id).to eq(inbox_x.id)
    end

    it "does not file the echo of an agent's reply the group's conversation reserved the id for" do
      deliver(inbox_x, group_message('OPEN-ECHO'))
      create(:message, conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                       sender: admin, sent_via_inbox_id: inbox_x.id, content_attributes: { pending_source_id: 'ECHO1' })
      x_digits = channel_x.phone_number.delete('+')

      expect { deliver(inbox_y, group_message('ECHO1', author: ["#{x_digits}@s.whatsapp.net", nil])) }
        .not_to change(Message, :count)
    end

    it 'applies a revoke inbox Y reports' do
      deliver(inbox_y, group_message('GONE'))
      revoke = group_message('REVOKE1', message: { protocolMessage: { type: 'REVOKE', key: { id: 'GONE' } } })

      deliver(inbox_y, revoke)

      expect(Message.find_by(source_id: 'GONE').deleted_by_contact).to be(true)
    end

    it 'applies an edit inbox Y reports' do
      deliver(inbox_y, group_message('EDITME', text: 'antes'))
      update = { key: { id: 'EDITME', remoteJid: group_jid, fromMe: false, participant: "#{author_lid}@lid" },
                 update: { message: { editedMessage: { message: { conversation: 'depois' } } } } }

      deliver(inbox_y, update, event: 'messages.update')

      expect(Message.find_by(source_id: 'EDITME').content).to eq('depois')
    end
  end

  context 'when a message sent while the group was off everywhere arrives after it was turned on' do
    before do
      deliver(inbox_x, group_message('SEEN5'))
      turn_on(inbox_x)
    end

    it 'files it nowhere, through either inbox' do
      sent_before = Whatsapp::Groups::SystemInbox.row_for(group_contact).group_filed_since.to_i - 60
      late = group_message('LATE1').merge(messageTimestamp: sent_before)

      expect { deliver(inbox_x, late) }.not_to change(Message, :count)
      expect { deliver(inbox_y, late) }.not_to change(Message, :count)
    end
  end

  # A conversation of the group contact in a real inbox, written before groups were kept in the
  # system inbox, which nothing files into any more.
  context 'when inbox Y kept a stray copy in a real conversation' do
    it "applies Y's edit to the copy in the group's conversation" do
      deliver(inbox_y, group_message('KEPT0'))
      turn_on(inbox_x)
      deliver(inbox_x, group_message('KEPT1', text: 'antes'))
      retired = create(:conversation, account: account, inbox: inbox_y, contact: group_contact,
                                      contact_inbox: inbox_y.contact_inboxes.find_by(source_id: group_source_id), status: :resolved)
      create(:message, conversation: retired, account: account, inbox: inbox_y, source_id: 'KEPT1', content: 'antes')
      edit = { key: { id: 'KEPT1', remoteJid: group_jid, fromMe: false, participant: "#{author_lid}@lid" },
               update: { message: { editedMessage: { message: { conversation: 'depois' } } } } }

      deliver(inbox_y, edit, event: 'messages.update')

      expect(group_conversation.messages.find_by(source_id: 'KEPT1').content).to eq('depois')
      expect(Message.find_by(inbox: inbox_y, source_id: 'KEPT1').content).to eq('antes')
    end

    it "applies this phone's read tick to its own copy" do
      deliver(inbox_y, group_message('KEPT2'))
      turn_on(inbox_x)
      deliver(inbox_x, group_message('KEPT3'))
      retired = create(:conversation, account: account, inbox: inbox_y, contact: group_contact,
                                      contact_inbox: inbox_y.contact_inboxes.find_by(source_id: group_source_id), status: :resolved)
      kept = create(:message, conversation: retired, account: account, inbox: inbox_y, source_id: 'KEPT3', message_type: :outgoing)
      tick = { key: { id: 'KEPT3', remoteJid: group_jid, fromMe: true }, update: { status: 4 } }

      deliver(inbox_y, tick, event: 'messages.update')

      expect(kept.reload.status).to eq('read')
    end
  end

  context 'with a roster sync' do
    let(:roster) { [{ id: '33333333@lid', phoneNumber: '5511933333333@s.whatsapp.net' }] }

    before do
      deliver(inbox_y, group_message('SEEN6'))
      turn_on(inbox_x)
      deliver(inbox_x, group_message('OPEN6'))
      # The provider answers the metadata at the top level, not under `data`.
      stub_request(:get, /group-metadata/).to_return(status: 200, body: { subject: 'Equipe', participants: roster }.to_json)
    end

    it 'applies the roster through any number still in the group, the group off there or not' do
      expect(channel_y.sync_group(group_conversation)).to be(true)
      expect(GroupMember.active.where(group_contact: group_contact).map { |member| member.contact.phone_number }).to eq(['+5511933333333'])
    end

    it 'applies no roster through a number that left the group' do
      inbox_y.contact_inboxes.find_by(source_id: group_source_id).mark_group_left!

      expect(channel_y.sync_group(group_conversation)).to be(false)
      expect(GroupMember.active.where(group_contact: group_contact).map { |member| member.contact.phone_number }).not_to include('+5511933333333')
    end

    it 'applies no roster once the group is off everywhere' do
      Whatsapp::Groups::Disable.everywhere(group_contact)

      expect(channel_x.sync_group(group_conversation)).to be(false)
    end
  end

  context 'with a roster sync of a group blocked meanwhile' do
    it 'applies no roster when the group is blocked while its metadata is fetched' do
      deliver(inbox_x, group_message('SEEN7'))
      turn_on(inbox_x)
      deliver(inbox_x, group_message('OPEN7'))
      conversation = group_conversation
      roster = [{ id: '44444444@lid', phoneNumber: '5511944444444@s.whatsapp.net' }]
      stub_request(:get, /group-metadata/).to_return do
        Contact.where(id: group_contact.id).update_all(blocked: true) # rubocop:disable Rails/SkipsModelValidations
        { status: 200, body: { subject: 'Equipe', participants: roster }.to_json }
      end

      expect(channel_x.sync_group(conversation)).to be(false)
      expect(Contact.where(account: account, identifier: '44444444@lid')).to be_empty
    end
  end

  context 'when the group is blocked' do
    before do
      turn_on(inbox_x)
      group_contact.update!(blocked: true)
    end

    it 'files nothing, even through the inbox it is on in' do
      expect { deliver(inbox_x, group_message('BLK1')) }.not_to change(Message, :count)
    end
  end

  context 'with a group event' do
    let(:subject_change) { [{ id: group_jid, subject: 'Novo nome', author: "#{author_lid}@lid" }] }

    it 'renames a group off everywhere without opening a conversation' do
      deliver(inbox_y, group_message('SEEN2'))

      expect { deliver(inbox_y, *subject_change, event: 'groups.update') }.not_to change(Conversation, :count)
      expect(group_contact.reload.name).to eq('Novo nome')
    end

    it 'writes the activity line once, whichever inboxes report it' do
      deliver(inbox_y, group_message('SEEN3'))
      turn_on(inbox_x)
      deliver(inbox_x, group_message('SEEN4'))

      deliver(inbox_y, *subject_change, event: 'groups.update')
      deliver(inbox_x, *subject_change, event: 'groups.update')

      expect(Message.where(message_type: :activity).count).to eq(1)
    end
  end

  context 'with groups.activity' do
    it 'records nothing when groups are turned off' do
      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
        deliver(inbox_y, { jid: group_jid, unreadCount: 3, lastMessageAt: timestamp }, event: 'groups.activity')
      end

      expect(group_contact).to be_nil
    end

    it 'records the activity of a group off everywhere without opening a conversation' do
      expect { deliver(inbox_y, { jid: group_jid, unreadCount: 3 }, event: 'groups.activity') }.not_to change(Conversation, :count)

      expect(inbox_y.contact_inboxes.find_by(source_id: group_source_id).group_last_activity_at).to be_present
    end
  end
end

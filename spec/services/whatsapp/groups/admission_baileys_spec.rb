require 'rails_helper'

# A group is hidden until an inbox owns it, and once owned it is one conversation in the
# owner, fed by every member inbox (Whatsapp::Groups::Admission).
describe Whatsapp::Groups::Admission do
  let(:account) { create(:account) }
  let(:token) { 'valid_token' }
  let(:owner_channel) { baileys_channel('+5511900000001', 'https://owner.baileys.test') }
  let(:member_channel) { baileys_channel('+5511900000002', 'https://member.baileys.test') }
  let(:owner_inbox) { owner_channel.inbox }
  let(:member_inbox) { member_channel.inbox }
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

  def make_owner(inbox)
    row = ContactInbox.find_or_create_by!(inbox: inbox, source_id: group_source_id) do |ci|
      ci.contact = group_contact || create(:contact, account: account, identifier: group_jid, group_type: :group, name: 'Equipe')
    end
    Whatsapp::Groups::OwnerChange.new(contact_inbox: row).perform
  end

  context 'when no inbox owns the group' do
    it 'files nothing and records that the inbox is in the group' do
      expect { deliver(member_inbox, group_message('HID1')) }
        .to not_change(Conversation, :count).and not_change(Message, :count)

      row = member_inbox.contact_inboxes.find_by(source_id: group_source_id)
      expect(row.group_role).to eq('hidden')
      expect(row.group_last_activity_at).to be_present
      expect(Contact.where(account: account, phone_number: "+#{author_phone}")).to be_empty
    end

    it "files no participant from a roster change, and records the inbox's own departure" do
      deliver(member_inbox, group_message('HID3'))
      update = { id: group_jid, action: 'remove', author: nil,
                 participants: [{ id: '11111111@lid', phoneNumber: '5511911111111@s.whatsapp.net' },
                                { id: '22222222@lid', phoneNumber: "#{member_channel.phone_number.delete('+')}@s.whatsapp.net" }] }

      service = Whatsapp::IncomingMessageBaileysService.new(inbox: member_inbox,
                                                            params: { webhookVerifyToken: token, event: 'group-participants.update', data: update })

      expect { service.perform }.not_to change(Contact, :count)
      expect(member_inbox.contact_inboxes.find_by(source_id: group_source_id)).to be_group_left
    end

    it 'files no one from a join request' do
      deliver(member_inbox, group_message('HID4'))
      request = { key: { id: 'REQ1', remoteJid: group_jid, fromMe: false, participant: "#{author_lid}@lid" }, messageTimestamp: timestamp,
                  messageStubType: 'GROUP_MEMBERSHIP_JOIN_APPROVAL_REQUEST_NON_ADMIN_ADD',
                  messageStubParameters: [{ lid: "#{author_lid}@lid", pn: "#{author_phone}@s.whatsapp.net" }.to_json, 'created'] }

      expect { deliver(member_inbox, request) }.not_to change(Contact, :count)
      expect(group_contact.reload.additional_attributes['pending_join_requests']).to be_blank
    end

    # The second inbox meets the hidden group through a photo: it records that it is in the
    # group and fetches nothing.
    it 'records a first photo through another member without fetching it' do
      deliver(member_inbox, group_message('HID11'))
      third_channel = baileys_channel('+5511900000003', 'https://third.baileys.test')
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      expect { deliver(third_channel.inbox, group_message('HIDPIC', message: photo)) }.not_to change(Message, :count)

      expect(third_channel.inbox.contact_inboxes.find_by(source_id: group_source_id)).to be_group_hidden
      expect(a_request(:get, /media/)).not_to have_been_made
    end

    it 'downloads no media for it' do
      deliver(member_inbox, group_message('HID2', message: { imageMessage: { mimetype: 'image/jpeg', url: 'https://x/y' } }))

      expect(a_request(:get, /media/)).not_to have_been_made
    end

    # A worker from the release before owners existed can open a group's thread after the
    # ownership backfill ran: the group adopts the inbox of that thread, by the backfill's
    # own rule, instead of going quiet in it. Only for threads opened in the deploy window.
    def record_cutover(at)
      create(:installation_config, name: Whatsapp::Groups::OwnerBackfill::CUTOVER_KEY, value: at.to_i)
    end

    it 'adopts as owner the inbox of a thread an older worker opened during the deploy' do
      record_cutover(1.hour.ago)
      deliver(member_inbox, group_message('HID5'))
      row = member_inbox.contact_inboxes.find_by(source_id: group_source_id)
      thread = create(:conversation, account: account, inbox: member_inbox, contact: group_contact, contact_inbox: row, group_type: :group)

      deliver(member_inbox, group_message('AFTER1'))

      expect(row.reload).to be_group_owner
      expect(Message.find_by(source_id: 'AFTER1').conversation).to eq(thread)
    end

    it 'lets that thread reply before the group speaks again, without adopting on the read' do
      record_cutover(1.hour.ago)
      deliver(member_inbox, group_message('HID7'))
      row = member_inbox.contact_inboxes.find_by(source_id: group_source_id)
      thread = create(:conversation, account: account, inbox: member_inbox, contact: group_contact, contact_inbox: row, group_type: :group)

      expect(thread.can_reply?).to be(true)
      expect(row.reload).to be_group_hidden
    end

    # A thread an agent opens or reopens once the deploy is over is not a choice of owner.
    it 'adopts nothing from a thread opened after the deploy window' do
      record_cutover(3.days.ago)
      deliver(member_inbox, group_message('HID6'))
      row = member_inbox.contact_inboxes.find_by(source_id: group_source_id)
      thread = create(:conversation, account: account, inbox: member_inbox, contact: group_contact, contact_inbox: row, group_type: :group)

      expect { deliver(member_inbox, group_message('AFTER2')) }.not_to change(Message, :count)
      expect(row.reload).to be_group_hidden
      expect(thread.can_reply?).to be(false)
    end

    it 'adopts nothing for a group an administrator hid, even from a thread reopened in the window' do
      record_cutover(1.hour.ago)
      deliver(member_inbox, group_message('HID8'))
      row = member_inbox.contact_inboxes.find_by(source_id: group_source_id)
      make_owner(member_inbox)
      thread = create(:conversation, account: account, inbox: member_inbox, contact: group_contact, contact_inbox: row, group_type: :group)
      Whatsapp::Groups::Hide.new(group_contact: group_contact).perform
      thread.update!(status: :open)

      expect { deliver(member_inbox, group_message('AFTER3')) }.not_to change(Message, :count)
      expect(row.reload).to be_group_hidden
    end

    # Contact attributes are editable through the API, the hide decision is not.
    it "keeps the hide decision when the group contact's attributes are edited" do
      record_cutover(1.hour.ago)
      deliver(member_inbox, group_message('HID9'))
      row = member_inbox.contact_inboxes.find_by(source_id: group_source_id)
      make_owner(member_inbox)
      thread = create(:conversation, account: account, inbox: member_inbox, contact: group_contact, contact_inbox: row, group_type: :group)
      Whatsapp::Groups::Hide.new(group_contact: group_contact).perform
      group_contact.update!(additional_attributes: {})
      thread.update!(status: :open)

      expect(thread.can_reply?).to be(false)
      expect { deliver(member_inbox, group_message('AFTER4')) }.not_to change(Message, :count)
    end

    # A thread an agent opens through the API for a group contact is not a group thread, and
    # no choice of owner.
    it 'adopts nothing from a thread an agent opened through the API' do
      record_cutover(1.hour.ago)
      deliver(member_inbox, group_message('HID10'))
      row = member_inbox.contact_inboxes.find_by(source_id: group_source_id)
      thread = create(:conversation, account: account, inbox: member_inbox, contact: group_contact, contact_inbox: row)
      thread.update_columns(group_type: :individual) # rubocop:disable Rails/SkipsModelValidations

      expect(thread.reload.can_reply?).to be(false)
      expect { deliver(member_inbox, group_message('AFTER5')) }.not_to change(Message, :count)
      expect(row.reload).to be_group_hidden
    end
  end

  context 'when the delivering inbox owns the group' do
    before { make_owner(owner_inbox) }

    it 'files the message in its own conversation, as before' do
      expect { deliver(owner_inbox, group_message('OWN1')) }.to change(owner_inbox.conversations, :count).by(1)

      message = owner_inbox.messages.find_by(source_id: 'OWN1')
      expect(message.conversation.contact).to eq(group_contact)
      expect(message.content_attributes).not_to have_key(Whatsapp::Groups::Admission::DELIVERED_BY)
    end
  end

  context 'when another inbox owns the group' do
    before do
      deliver(member_inbox, group_message('SEEN'))
      make_owner(owner_inbox)
    end

    it "files the message in the owner's conversation and nowhere else" do
      expect { deliver(member_inbox, group_message('REL1')) }.to change(Message, :count).by(1)

      message = Message.find_by(source_id: 'REL1')
      expect(message.inbox).to eq(owner_inbox)
      expect(message.conversation.inbox).to eq(owner_inbox)
      expect(message).to be_incoming
      expect(message.sender.phone_number).to eq("+#{author_phone}")
      expect(member_inbox.conversations).to be_empty
    end

    it 'files a message delivered by both inboxes once' do
      deliver(member_inbox, group_message('TWICE'))
      deliver(owner_inbox, group_message('TWICE'))
      deliver(member_inbox, group_message('TWICE'))

      expect(Message.where(source_id: 'TWICE').count).to eq(1)
    end

    it 'downloads the media once, through the inbox that delivered it' do
      member_media = stub_request(:get, member_channel.media_url('PIC1')).to_return(status: 200, body: 'jpeg')
      owner_media = stub_request(:get, owner_channel.media_url('PIC1')).to_return(status: 200, body: 'jpeg')
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      deliver(member_inbox, group_message('PIC1', message: photo))
      deliver(owner_inbox, group_message('PIC1', message: photo))

      expect(member_media).to have_been_requested.once
      expect(owner_media).not_to have_been_requested
      expect(Message.find_by(source_id: 'PIC1').attachments.count).to eq(1)
    end

    # The owner's chat lock is held for as long as the filing takes, and a large file would
    # hold it past its lease: the member fetches the file before taking it.
    it 'fetches relayed media before taking the owner chat lock' do
      stub_request(:get, owner_channel.media_url('PIC2')).to_return(status: 200, body: 'jpeg')
      inside_lock = false
      allow(described_class).to receive(:with_owner_lock).and_wrap_original do |original, *args, **kwargs, &block|
        original.call(*args, **kwargs) do
          inside_lock = true
          block.call
        ensure
          inside_lock = false
        end
      end
      fetched_inside_lock = []
      stub_request(:get, member_channel.media_url('PIC2')).to_return do
        fetched_inside_lock << inside_lock
        { status: 200, body: 'jpeg' }
      end
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      deliver(member_inbox, group_message('PIC2', message: photo))

      expect(fetched_inside_lock).to eq([false])
      expect(Message.find_by(source_id: 'PIC2').attachments.count).to eq(1)
    end

    # The member inbox has not recorded the group yet: its first delivery is a photo.
    it 'fetches the media of a first delivery through a member that had not seen the group' do
      third_channel = baileys_channel('+5511900000003', 'https://third.baileys.test')
      third_media = stub_request(:get, third_channel.media_url('PIC4')).to_return(status: 200, body: 'jpeg')
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      deliver(third_channel.inbox, group_message('PIC4', message: photo))

      expect(third_media).to have_been_requested.once
      message = Message.find_by(source_id: 'PIC4')
      expect(message.inbox).to eq(owner_inbox)
      expect(message.attachments.count).to eq(1)
    end

    it "fetches the owner's own media before taking its chat lock" do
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
      stub_request(:get, owner_channel.media_url('PIC3')).to_return do
        fetched_inside_lock << inside_lock
        { status: 200, body: 'jpeg' }
      end
      photo = { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } }

      deliver(owner_inbox, group_message('PIC3', message: photo))

      expect(fetched_inside_lock).to eq([false])
      expect(Message.find_by(source_id: 'PIC3').attachments.count).to eq(1)
    end

    it "files the member phone's own message as that participant's" do
      deliver(member_inbox, group_message('MINE', from_me: true))

      message = Message.find_by(source_id: 'MINE')
      expect(message).to be_incoming
      expect(message.inbox).to eq(owner_inbox)
      expect(message.sender.phone_number).to eq(member_channel.phone_number)
    end

    it "files what the owner's number wrote as the owner's own message" do
      owner_digits = owner_channel.phone_number.delete('+')
      deliver(member_inbox, group_message('BYOWNER', author: ["#{owner_digits}@s.whatsapp.net", nil]))

      message = Message.find_by(source_id: 'BYOWNER')
      expect(message).to be_outgoing
      expect(message.sender).to be_nil
    end

    it "does not file the echo of an agent's reply the owner has reserved the id for" do
      conversation = owner_inbox.conversations.first || create(:conversation, account: account, inbox: owner_inbox,
                                                                              contact: group_contact, group_type: :group,
                                                                              contact_inbox: owner_inbox.contact_inboxes.first)
      create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing,
                       content_attributes: { pending_source_id: 'ECHO1' })
      owner_digits = owner_channel.phone_number.delete('+')

      expect { deliver(member_inbox, group_message('ECHO1', author: ["#{owner_digits}@s.whatsapp.net", nil])) }
        .not_to change(Message, :count)
    end

    it 'applies a revoke the member inbox reports' do
      deliver(member_inbox, group_message('GONE'))
      revoke = group_message('REVOKE1', message: { protocolMessage: { type: 'REVOKE', key: { id: 'GONE' } } })

      deliver(member_inbox, revoke)

      expect(Message.find_by(source_id: 'GONE').deleted_by_contact).to be(true)
    end

    it 'applies an edit the member inbox reports' do
      deliver(member_inbox, group_message('EDITME', text: 'antes'))
      update = { key: { id: 'EDITME', remoteJid: group_jid, fromMe: false, participant: "#{author_lid}@lid" },
                 update: { message: { editedMessage: { message: { conversation: 'depois' } } } } }

      deliver(member_inbox, update, event: 'messages.update')

      expect(Message.find_by(source_id: 'EDITME').content).to eq('depois')
    end
  end

  context 'when a message sent while the group was hidden arrives after it was shown' do
    before do
      deliver(owner_inbox, group_message('SEEN5'))
      make_owner(owner_inbox)
    end

    it 'files it nowhere, through the owner or a member' do
      sent_before = owner_inbox.contact_inboxes.find_by(source_id: group_source_id).group_filed_since.to_i - 60
      late = group_message('LATE1').merge(messageTimestamp: sent_before)

      expect { deliver(owner_inbox, late) }.not_to change(Message, :count)
      expect { deliver(member_inbox, late) }.not_to change(Message, :count)
    end
  end

  context 'when the member inbox kept a copy from before the group had an owner' do
    it "applies the member's edit to the owner's copy" do
      deliver(member_inbox, group_message('KEPT0'))
      make_owner(owner_inbox)
      deliver(owner_inbox, group_message('KEPT1', text: 'antes'))
      retired = create(:conversation, account: account, inbox: member_inbox, contact: group_contact,
                                      contact_inbox: member_inbox.contact_inboxes.find_by(source_id: group_source_id), status: :resolved)
      create(:message, conversation: retired, account: account, inbox: member_inbox, source_id: 'KEPT1', content: 'antes')
      edit = { key: { id: 'KEPT1', remoteJid: group_jid, fromMe: false, participant: "#{author_lid}@lid" },
               update: { message: { editedMessage: { message: { conversation: 'depois' } } } } }

      deliver(member_inbox, edit, event: 'messages.update')

      expect(owner_inbox.messages.find_by(source_id: 'KEPT1').content).to eq('depois')
    end

    it "applies this phone's read tick to its own copy" do
      deliver(member_inbox, group_message('KEPT2'))
      make_owner(owner_inbox)
      deliver(owner_inbox, group_message('KEPT3'))
      retired = create(:conversation, account: account, inbox: member_inbox, contact: group_contact,
                                      contact_inbox: member_inbox.contact_inboxes.find_by(source_id: group_source_id), status: :resolved)
      kept = create(:message, conversation: retired, account: account, inbox: member_inbox, source_id: 'KEPT3', message_type: :outgoing)
      tick = { key: { id: 'KEPT3', remoteJid: group_jid, fromMe: true }, update: { status: 4 } }

      deliver(member_inbox, tick, event: 'messages.update')

      expect(kept.reload.status).to eq('read')
    end
  end

  context 'with a roster sync' do
    it 'applies no roster through an inbox that does not own the group' do
      deliver(member_inbox, group_message('SEEN6'))
      make_owner(owner_inbox)
      conversation = create(:conversation, account: account, inbox: member_inbox, contact: group_contact,
                                           contact_inbox: member_inbox.contact_inboxes.find_by(source_id: group_source_id))
      roster = [{ id: '33333333@lid', phoneNumber: '5511933333333@s.whatsapp.net' }]
      stub_request(:get, /group-metadata/).to_return(status: 200, body: { data: { subject: 'Equipe', participants: roster } }.to_json)

      expect { member_channel.sync_group(conversation) }.not_to change(GroupMember, :count)
    end

    it 'applies no roster when the group is blocked while its metadata is fetched' do
      deliver(owner_inbox, group_message('SEEN7'))
      make_owner(owner_inbox)
      conversation = create(:conversation, account: account, inbox: owner_inbox, contact: group_contact,
                                           contact_inbox: owner_inbox.contact_inboxes.find_by(source_id: group_source_id))
      roster = [{ id: '44444444@lid', phoneNumber: '5511944444444@s.whatsapp.net' }]
      stub_request(:get, /group-metadata/).to_return do
        Contact.where(id: group_contact.id).update_all(blocked: true) # rubocop:disable Rails/SkipsModelValidations
        { status: 200, body: { data: { subject: 'Equipe', participants: roster } }.to_json }
      end

      expect(owner_channel.sync_group(conversation)).to be(false)
      expect(Contact.where(account: account, identifier: '44444444@lid')).to be_empty
    end
  end

  context 'when the group is blocked' do
    before do
      make_owner(owner_inbox)
      group_contact.update!(blocked: true)
    end

    it 'files nothing, even in the owner' do
      expect { deliver(owner_inbox, group_message('BLK1')) }.not_to change(Message, :count)
    end
  end

  context 'with a group event' do
    let(:subject_change) { [{ id: group_jid, subject: 'Novo nome', author: "#{author_lid}@lid" }] }

    it 'renames a hidden group without opening a conversation' do
      deliver(member_inbox, group_message('SEEN2'))

      expect { deliver(member_inbox, *subject_change, event: 'groups.update') }.not_to change(Conversation, :count)
      expect(group_contact.reload.name).to eq('Novo nome')
    end

    it "writes the activity line once, from the owner's own report" do
      deliver(member_inbox, group_message('SEEN3'))
      make_owner(owner_inbox)
      deliver(owner_inbox, group_message('SEEN4'))

      deliver(member_inbox, *subject_change, event: 'groups.update')
      deliver(owner_inbox, *subject_change, event: 'groups.update')

      expect(Message.where(message_type: :activity).count).to eq(1)
    end
  end

  context 'with groups.activity' do
    it 'records nothing when groups are turned off' do
      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
        deliver(member_inbox, { jid: group_jid, unreadCount: 3, lastMessageAt: timestamp }, event: 'groups.activity')
      end

      expect(group_contact).to be_nil
    end

    it 'records the activity of a hidden group without opening a conversation' do
      expect { deliver(member_inbox, { jid: group_jid, unreadCount: 3 }, event: 'groups.activity') }.not_to change(Conversation, :count)

      expect(member_inbox.contact_inboxes.find_by(source_id: group_source_id).group_last_activity_at).to be_present
    end
  end
end

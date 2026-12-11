require 'rails_helper'

# A group's messages are kept only while it is on in at least one inbox whose number is in it, and
# then they are filed once in the group's one conversation in the account's system inbox, whichever
# member number delivered them (Whatsapp::Groups::Admission). The session layer side, which serves
# the native connector (X) and uazapi (Y).
RSpec.describe Whatsapp::Groups::Admission do
  let(:model) { Whatsapp::Session::Model }
  # The system inbox path, kept until the move to replicas (#1134) is rolled out everywhere.
  let(:account) { create(:account, settings: { 'whatsapp_group_replicas' => false }) }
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

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
  end

  def inbound(id, text: 'oi grupo', from_me: false, sender: author, **overrides)
    attributes = { id: id, chat: group, sender: sender, from_me: from_me, timestamp: (1.minute.from_now.to_f * 1000).to_i,
                   content: model::Content::Text.new(body: text) }
    model::InboundMessage.new(**attributes, **overrides)
  end

  def reaction_time = (1.minute.from_now.to_f * 1000).to_i

  def number_y = model::Party.new(phone: channel_y.phone_number.delete('+'), lid: nil, push_name: nil)

  def deliver(channel, payload)
    Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(payload, epoch: 1, seq: 1))
  end

  def deliver_message(channel, message) = deliver(channel, model::Events::MessageReceived.new(message: message))

  def group_contact = Contact.find_by(account: account, identifier: group.to_jid)

  def system_inbox = Whatsapp::Groups::SystemInbox.find(account)
  def filed_since = Whatsapp::Groups::SystemInbox.row_for(group_contact).group_filed_since

  def turn_on(inbox)
    Whatsapp::Groups::Enable.new(contact_inbox: inbox.contact_inboxes.find_by!(source_id: group.id)).perform
  end

  context 'when the group is off in every inbox' do
    it 'files nothing, files no participant, and records that the inbox is in the group' do
      expect(deliver_message(channel_y, inbound('3EB0HID1'))).to eq(:ignored)

      expect(Message.count).to eq(0)
      expect(Conversation.count).to eq(0)
      expect(Contact.where(account: account, identifier: "#{author.lid}@lid")).to be_empty
      expect(inbox_y.contact_inboxes.find_by(source_id: group.id).group_last_activity_at).to be_present
    end

    it "records the inbox's own leave and rejoin without filing anybody" do
      deliver_message(channel_y, inbound('3EB0HID2'))
      row = inbox_y.contact_inboxes.find_by(source_id: group.id)

      deliver(channel_y, model::Events::GroupUpdated.new(group: group, actor: nil,
                                                         changes: model::Events::GroupUpdated::Changes.new(leave: [number_y])))
      expect(row.reload).to be_group_left

      deliver(channel_y, model::Events::GroupUpdated.new(group: group, actor: author,
                                                         changes: model::Events::GroupUpdated::Changes.new(join: [number_y])))
      expect(row.reload).not_to be_group_left
      expect(GroupMember.count).to eq(0)
    end

    it 'files again through an inbox the group is on in whose number left and rejoined the group' do
      deliver_message(channel_x, inbound('3EB0BACK1'))
      turn_on(inbox_x)
      row = inbox_x.contact_inboxes.find_by(source_id: group.id)
      row.mark_group_left!
      info = model::GroupInfo.new(group: group, subject: 'Equipe', participants: [])

      deliver(channel_x, model::Events::GroupJoined.new(info: info))

      expect(row.reload).not_to be_group_left
      expect(described_class.new(inbox: inbox_x, group_contact_inbox: row)).to be_filed
    end

    # X keeps the group, so the event takes the path that files participants: Y's own join still
    # brings Y back.
    it 'records the rejoin of a number while another inbox keeps the group' do
      deliver_message(channel_x, inbound('3EB0KEEP1'))
      deliver_message(channel_y, inbound('3EB0KEEP2'))
      turn_on(inbox_x)
      turn_on(inbox_y)
      row = inbox_y.contact_inboxes.find_by(source_id: group.id)
      row.mark_group_left!

      deliver(channel_y, model::Events::GroupUpdated.new(group: group, actor: author,
                                                         changes: model::Events::GroupUpdated::Changes.new(join: [number_y])))

      expect(row.reload).not_to be_group_left
    end

    it 'files nothing from the history either' do
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: channel_y, messages: [inbound('3EB0HIST1')]).perform

      expect(Message.count).to eq(0)
    end
  end

  context 'when the inbox shows new groups automatically' do
    before { inbox_y.update!(whatsapp_groups_auto_show: true) }

    it "turns the group on there and files its first message in the system inbox's conversation" do
      expect(deliver_message(channel_y, inbound('3EBAUTO1', timestamp: (20.seconds.ago.to_f * 1000).to_i))).to eq(:handled)

      expect(inbox_y.contact_inboxes.find_by!(source_id: group.id)).to be_group_enabled
      expect(Message.find_by!(source_id: '3EBAUTO1').conversation.inbox_id).to eq(system_inbox.id)
    end

    it 'turns the group on here too, filing into the same conversation' do
      deliver_message(channel_x, inbound('3EBAUTO2'))
      turn_on(inbox_x)

      deliver_message(channel_y, inbound('3EBAUTO3'))

      expect(inbox_y.contact_inboxes.find_by!(source_id: group.id)).to be_group_enabled
      expect(Message.find_by!(source_id: '3EBAUTO3').conversation.inbox_id).to eq(system_inbox.id)
    end

    # Offline when the group was created, the inbox learns of it from the gap the import fills.
    it 'shows a new group from the messages the inbox missed while offline, and not from its archive' do
      old = inbound('3EBARCH1', timestamp: (5.days.ago.to_f * 1000).to_i)
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: channel_y, messages: [old], watermark: 3.days.ago).perform
      expect(inbox_y.contact_inboxes.find_by!(source_id: group.id)).not_to be_group_enabled

      # Two slices of the same gap, the newer one imported first.
      [inbound('3EBGAP2', timestamp: (1.hour.ago.to_f * 1000).to_i), inbound('3EBGAP1', timestamp: (2.hours.ago.to_f * 1000).to_i)].each do |slice|
        Whatsapp::Session::Inbound::HistoryImporter.new(channel: channel_y, messages: [slice], watermark: 3.days.ago).perform
      end

      expect(inbox_y.contact_inboxes.find_by!(source_id: group.id)).to be_group_enabled
      gap = Message.where(source_id: %w[3EBGAP1 3EBGAP2])
      expect(gap.count).to eq(2)
      expect(gap.pluck(:conversation_id).uniq.size).to eq(1)
    end
  end

  context 'when the group is on in X and off in Y' do
    before do
      deliver_message(channel_y, inbound('3EB0SEEN'))
      deliver_message(channel_x, inbound('3EB0SEEN'))
      turn_on(inbox_x)
    end

    it "files what Y delivers in the system inbox's conversation and nowhere else" do
      expect(deliver_message(channel_y, inbound('3EB0REL1'))).to eq(:handled)

      message = Message.find_by(source_id: '3EB0REL1')
      expect(message.inbox).to eq(system_inbox)
      expect(message.conversation.contact_inbox).to eq(Whatsapp::Groups::SystemInbox.row_for(group_contact))
      expect(message.sender.identifier).to eq("#{author.lid}@lid")
      expect(message.content_attributes[Whatsapp::Groups::Admission::DELIVERED_BY]).to eq(inbox_y.id)
      expect(inbox_y.conversations).to be_empty
      expect(inbox_x.conversations).to be_empty
    end

    it 'files a message both inboxes deliver once' do
      deliver_message(channel_y, inbound('3EB0TWICE'))

      expect(deliver_message(channel_x, inbound('3EB0TWICE'))).to eq(:duplicate)
      expect(deliver_message(channel_y, inbound('3EB0TWICE'))).to eq(:duplicate)
      expect(Message.where(source_id: '3EB0TWICE').count).to eq(1)
    end

    it "files what Y's phone typed as sent through Y's number" do
      deliver_message(channel_y, inbound('3EB0MINE', from_me: true, sender: nil))

      message = Message.find_by(source_id: '3EB0MINE')
      expect(message).to be_outgoing
      expect(message.sender).to be_nil
      expect(message.sent_via_inbox_id).to eq(inbox_y.id)
    end

    it "files what Y's number wrote, delivered by X, as sent through Y's number" do
      number_y = model::Party.new(phone: channel_y.phone_number.delete('+'), lid: nil, push_name: nil)
      deliver_message(channel_x, inbound('3EB0BYMEMBER', sender: number_y))

      message = Message.find_by(source_id: '3EB0BYMEMBER')
      expect(message).to be_outgoing
      expect(message.sender).to be_nil
      expect(message.sent_via_inbox_id).to eq(inbox_y.id)
    end

    it "files what X's number wrote, delivered by Y, as sent through X's number" do
      number_x = model::Party.new(phone: channel_x.phone_number.delete('+'), lid: nil, push_name: nil)
      deliver_message(channel_y, inbound('3EB0BYOWNER', sender: number_x))

      message = Message.find_by(source_id: '3EB0BYOWNER')
      expect(message).to be_outgoing
      expect(message.sender).to be_nil
      expect(message.sent_via_inbox_id).to eq(inbox_x.id)
    end

    it 'applies an edit Y reports' do
      deliver_message(channel_y, inbound('3EB0EDIT', text: 'antes'))

      deliver(channel_y, model::Events::MessageEdited.new(chat: group, sender: author, message_id: '3EB0EDIT',
                                                          content: model::Content::Text.new(body: 'depois')))

      expect(Message.find_by(source_id: '3EB0EDIT').content).to eq('depois')
    end

    it "lands a reaction Y reports on the target in the system inbox's conversation" do
      deliver_message(channel_y, inbound('3EB0TARGET'))

      deliver(channel_y, model::Events::MessageReaction.new(id: '3EB0REACT', chat: group, sender: author, from_me: false,
                                                            target_id: '3EB0TARGET', emoji: '👍', timestamp: reaction_time))

      reaction = Message.find_by(source_id: '3EB0REACT')
      expect(reaction.conversation).to eq(Message.find_by(source_id: '3EB0TARGET').conversation)
      expect(reaction.inbox).to eq(system_inbox)
    end

    # Reactions are kept one per reactor: X's number and Y's number reacting to
    # the same message are two reactions, and one taken back leaves the other.
    it "keeps the reactions of two of the account's numbers to the same message apart" do
      deliver_message(channel_y, inbound('3EB0TGTBOTH'))
      react = lambda do |channel, id, emoji|
        deliver(channel, model::Events::MessageReaction.new(id: id, chat: group, sender: nil, from_me: true, target_id: '3EB0TGTBOTH',
                                                            emoji: emoji, timestamp: reaction_time))
      end

      react.call(channel_x, '3EB0OWNREACT', '👍')
      react.call(channel_y, '3EB0MEMREACT', '❤️')
      react.call(channel_y, '3EB0MEMUNREACT', '')

      reaction_x = Message.find_by!(source_id: '3EB0OWNREACT')
      expect(reaction_x.content).to eq('👍')
      expect(reaction_x.content_attributes['deleted']).to be_blank
    end

    # A reaction X's phone made stays X's when the group is turned off in X and on in Y.
    it "keeps X's reaction when the group is turned off in X and Y reacts too" do
      deliver_message(channel_y, inbound('3EB0TGTMOVE'))
      react = lambda do |channel, id, emoji|
        deliver(channel, model::Events::MessageReaction.new(id: id, chat: group, sender: nil, from_me: true, target_id: '3EB0TGTMOVE',
                                                            emoji: emoji, timestamp: reaction_time))
      end
      react.call(channel_x, '3EB0OLDOWNER', '👍')
      turn_on(inbox_y)
      Whatsapp::Groups::Disable.new(contact_inbox: inbox_x.contact_inboxes.find_by!(source_id: group.id)).perform

      react.call(channel_y, '3EB0NEWOWNER', '❤️')

      expect(Message.find_by!(source_id: '3EB0OLDOWNER').content).to eq('👍')
      expect(Message.find_by!(source_id: '3EB0NEWOWNER').content).to eq('❤️')
    end

    # It proves Y was listening, not X: counted, X's history import would file what it missed during
    # its own outage as archive.
    it "keeps a reaction Y delivered out of X's coverage" do
      deliver_message(channel_y, inbound('3EB0TGTCOV'))
      deliver(channel_y, model::Events::MessageReaction.new(id: '3EB0REACTCOV', chat: group, sender: author, from_me: false,
                                                            target_id: '3EB0TGTCOV', emoji: '👍', timestamp: reaction_time))

      expect(Message.find_by(source_id: '3EB0REACTCOV').inbox).to eq(system_inbox)
      expect(Whatsapp::Session::Inbound::Coverage.watermark(inbox_x)).to be_nil
    end

    it 'keeps no history sent while the group was off everywhere, even through X' do
      sent_before = (1.hour.ago.to_f * 1000).to_i
      sent_after = (1.minute.from_now.to_f * 1000).to_i
      messages = [inbound('3EB0OLD', timestamp: sent_before), inbound('3EB0NEW', timestamp: sent_after)]
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: channel_x, messages: messages).perform

      expect(Message.find_by(source_id: '3EB0OLD')).to be_nil
      expect(Message.find_by(source_id: '3EB0NEW')).to be_present
    end

    # Every number of the account writes as the account: Y's phone deleting what Y sent is the
    # account deleting its own message, wiped as when it is deleted from Chatwoot.
    it "wipes Y's own message when Y's phone deletes it" do
      deliver_message(channel_y, inbound('3EB0DEL', text: 'apagada', from_me: true, sender: nil))

      deliver(channel_y, model::Events::MessageRevoked.new(chat: group, sender: nil, message_id: '3EB0DEL', message_author: nil, by: 'self'))

      message = Message.find_by(source_id: '3EB0DEL')
      expect(message.content_attributes['deleted']).to be(true)
      expect(message.content).to eq(I18n.t('conversations.messages.deleted'))
    end

    # X's phone deleting what Y sent is a group admin deleting somebody else's message.
    it "marks Y's message deleted by X's phone as the contact's, keeping what was said" do
      deliver_message(channel_y, inbound('3EB0DELX', text: 'de Y', from_me: true, sender: nil))

      deliver(channel_x, model::Events::MessageRevoked.new(chat: group, sender: nil, message_id: '3EB0DELX', message_author: nil, by: 'self'))

      message = Message.find_by(source_id: '3EB0DELX')
      expect(message.deleted_by_contact).to be(true)
      expect(message.content).to eq('de Y')
    end

    it "keeps X's own message when a group admin deletes it" do
      number_x = model::Party.new(phone: channel_x.phone_number.delete('+'), lid: nil, push_name: nil)
      deliver_message(channel_y, inbound('3EB0OWNMSG', text: 'do dono', sender: number_x))

      deliver(channel_y, model::Events::MessageRevoked.new(chat: group, sender: author, message_id: '3EB0OWNMSG', message_author: nil,
                                                           by: 'contact'))

      message = Message.find_by(source_id: '3EB0OWNMSG')
      expect(message.deleted_by_contact).to be(true)
      expect(message.content).to eq('do dono')
    end

    # Revoked from X's own phone and delivered by Y: the message is wiped, and still says which
    # inbox received it, which X's history coverage reads.
    it "keeps the delivery marker when X's phone revokes a message Y delivered" do
      number_x = model::Party.new(phone: channel_x.phone_number.delete('+'), lid: nil, push_name: nil)
      deliver_message(channel_y, inbound('3EB0OWNDEL', text: 'do dono', sender: number_x))

      deliver(channel_y, model::Events::MessageRevoked.new(chat: group, sender: number_x, message_id: '3EB0OWNDEL',
                                                           message_author: nil, by: 'contact'))

      message = Message.find_by(source_id: '3EB0OWNDEL')
      expect(message.content_attributes).to include('deleted' => true, described_class::DELIVERED_BY => inbox_y.id)
    end

    it 'files no live message sent while the group was off everywhere, however late it arrives' do
      sent_before = ((filed_since - 1.minute).to_f * 1000).to_i

      expect(deliver_message(channel_y, inbound('3EB0LATELIVE', timestamp: sent_before))).to eq(:ignored)
      expect(Message.find_by(source_id: '3EB0LATELIVE')).to be_nil
    end

    it "applies Y's edit to the system inbox's copy, not to a stray copy in Y" do
      deliver_message(channel_y, inbound('3EB0KEPT', text: 'antes'))
      retired = create(:conversation, account: account, inbox: inbox_y, contact: group_contact,
                                      contact_inbox: inbox_y.contact_inboxes.find_by(source_id: group.id), status: :resolved)
      create(:message, conversation: retired, account: account, inbox: inbox_y, source_id: '3EB0KEPT', content: 'antes')

      deliver(channel_y, model::Events::MessageEdited.new(chat: group, sender: author, message_id: '3EB0KEPT',
                                                          content: model::Content::Text.new(body: 'depois')))

      expect(system_inbox.messages.find_by(source_id: '3EB0KEPT').content).to eq('depois')
    end

    it 'fetches a recovered file through the inbox whose delivery recovered it' do
      placeholder = model::Content::Unsupported.new(reason: 'undecryptable', detail: nil)
      deliver_message(channel_y, inbound('3EB0CLAIM', content: placeholder))

      deliver_message(channel_x, inbound('3EB0CLAIM', text: 'legível em X'))

      message = Message.find_by(source_id: '3EB0CLAIM')
      expect(message.content_attributes[described_class::DELIVERED_BY]).to eq(inbox_x.id)
      expect(described_class.media_channel(message)).to eq(channel_x)
    end

    it 'files a message whose provider sent no timestamp' do
      expect(deliver_message(channel_y, inbound('3EB0NOTIME', timestamp: nil))).to eq(:handled)
      expect(Message.find_by(source_id: '3EB0NOTIME').inbox).to eq(system_inbox)
    end

    # Turning the group on in Y and off in X keeps the boundary and the conversation: what was
    # already filed stays, and what never arrived is filed once, in the same conversation.
    it 'files a message delivered across a change of the inboxes the group is on in once' do
      deliver_message(channel_x, inbound('3EB0BEFORE'))
      turn_on(inbox_y)
      Whatsapp::Groups::Disable.new(contact_inbox: inbox_x.contact_inboxes.find_by!(source_id: group.id)).perform

      expect(deliver_message(channel_y, inbound('3EB0BEFORE'))).to eq(:duplicate)
      expect(Message.where(source_id: '3EB0BEFORE').count).to eq(1)
      expect(deliver_message(channel_y, inbound('3EB0LATE'))).to eq(:handled)
      expect(Message.find_by(source_id: '3EB0LATE').conversation).to eq(Message.find_by(source_id: '3EB0BEFORE').conversation)
      expect(Message.find_by(source_id: '3EB0LATE').inbox).to eq(system_inbox)
    end

    it 'ignores a download failure another phone reports for a file this one delivered' do
      deliver_message(channel_y, inbound('3EB0FILE'))
      message = Message.find_by(source_id: '3EB0FILE')

      failure = model::Events::MediaDownloadFailed.new(chat: group, message_id: '3EB0FILE', reason: 'expired', recoverable: false)
      expect(deliver(channel_x, failure)).to eq(:ignored)
      expect(message.reload.content_attributes['is_unsupported']).to be_falsey

      expect(deliver(channel_y, failure)).to eq(:handled)
      expect(message.reload.content_attributes['is_unsupported']).to be(true)
    end

    it "leaves the conversation's unread state alone when a member phone reads the group" do
      deliver_message(channel_y, inbound('3EB0UNREAD'))
      conversation = Message.find_by(source_id: '3EB0UNREAD').conversation
      conversation.update_columns(agent_last_seen_at: 1.day.ago) # rubocop:disable Rails/SkipsModelValidations

      deliver(channel_y, model::Events::MessageReceipt.new(chat: group, message_ids: ['3EB0UNREAD'], type: 'read'))

      expect(conversation.reload.agent_last_seen_at).to be < 1.hour.ago
    end

    it "keeps a group administrator's role when Y delivers their message" do
      deliver_message(channel_y, inbound('3EB0ADM1'))
      member = GroupMember.find_by(group_contact: group_contact)
      member.update!(role: :admin)

      deliver_message(channel_y, inbound('3EB0ADM2'))

      expect(member.reload.role).to eq('admin')
    end

    it 'replaces a placeholder another member stored with the message once it is readable' do
      placeholder = model::Content::Unsupported.new(reason: 'undecryptable', detail: nil)
      deliver_message(channel_y, inbound('3EB0LATE', content: placeholder))

      expect(deliver_message(channel_y, inbound('3EB0LATE', text: 'agora legível'))).to eq(:handled)
      expect(Message.find_by(source_id: '3EB0LATE').content).to eq('agora legível')
    end

    it 'files no reaction made while the group was off everywhere, however late it arrives' do
      deliver_message(channel_y, inbound('3EB0TGT3'))
      made_before = ((filed_since - 1.minute).to_f * 1000).to_i
      reaction = model::Events::MessageReaction.new(id: '3EB0OLDREACT', chat: group, sender: author, from_me: false,
                                                    target_id: '3EB0TGT3', emoji: '👍', timestamp: made_before)

      expect(deliver(channel_y, reaction)).to eq(:ignored)
      expect(Message.find_by(source_id: '3EB0OLDREACT')).to be_nil
    end

    # Any number still in the group carries the same roster: while the group is kept, it is applied
    # whichever member reports it, the group on there or not.
    it 'applies the roster snapshot Y reports on joining, while the group is kept' do
      info = model::GroupInfo.new(group: group, subject: 'Equipe',
                                  participants: [model::GroupInfo::Participant.new(party: model::Party.new(phone: '5541977776666'),
                                                                                   role: 'admin')])

      expect { deliver(channel_y, model::Events::GroupJoined.new(info: info)) }.to change(GroupMember, :count).by(1)
    end

    it 'applies no roster snapshot once the group is off everywhere' do
      Whatsapp::Groups::Disable.everywhere(group_contact)
      info = model::GroupInfo.new(group: group, subject: 'Equipe',
                                  participants: [model::GroupInfo::Participant.new(party: model::Party.new(phone: '5541977776666'),
                                                                                   role: 'admin')])

      expect { deliver(channel_y, model::Events::GroupJoined.new(info: info)) }.not_to change(GroupMember, :count)
    end

    it 'waits for the reaction a removal Y delivered overtook' do
      deliver_message(channel_y, inbound('3EB0TGT2'))
      removal = model::Events::MessageReaction.new(id: '3EB0UNREACT', chat: group, sender: author, from_me: false,
                                                   target_id: '3EB0TGT2', emoji: '', timestamp: reaction_time)

      expect(deliver(channel_y, removal)).to eq(:deferred)
    end

    # Any member's import files the group's history in the system inbox, once, and only what was
    # sent while the group was kept.
    it "files the group's history Y imports in the system inbox, once, from the group's boundary" do
      old = inbound('3EB0HISTOLD', timestamp: (1.hour.ago.to_f * 1000).to_i)
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: channel_y, messages: [inbound('3EB0HIST2'), old]).perform
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: channel_x, messages: [inbound('3EB0HIST2')]).perform

      expect(Message.where(source_id: '3EB0HIST2').pluck(:inbox_id)).to eq([system_inbox.id])
      expect(Message.find_by(source_id: '3EB0HISTOLD')).to be_nil
    end

    it 'writes the activity line of a group event once, whichever member reports it' do
      change = model::Events::GroupUpdated.new(group: group, actor: author, changes: model::Events::GroupUpdated::Changes.new(subject: 'Novo nome'))
      deliver(channel_y, change)
      deliver(channel_x, change)

      expect(Message.where(message_type: :activity).count).to eq(1)
      expect(group_contact.reload.name).to eq('Novo nome')
    end
  end
end

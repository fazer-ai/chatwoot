require 'rails_helper'

# A group is hidden until an inbox owns it, and once owned it is one conversation in the
# owner, fed by every member inbox (Whatsapp::Groups::Admission). The session layer side,
# which serves the native connector and uazapi.
RSpec.describe Whatsapp::Groups::Admission do
  let(:model) { Whatsapp::Session::Model }
  let(:account) { create(:account) }
  let(:owner_channel) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000001', provider: 'native', validate_provider_config: false,
                              sync_templates: false)
  end
  let(:member_channel) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000002', provider: 'uazapi', validate_provider_config: false,
                              sync_templates: false)
  end
  let(:owner_inbox) { owner_channel.inbox }
  let(:member_inbox) { member_channel.inbox }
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

  def member_number = model::Party.new(phone: member_channel.phone_number.delete('+'), lid: nil, push_name: nil)

  def deliver(channel, payload)
    Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(payload, epoch: 1, seq: 1))
  end

  def deliver_message(channel, message) = deliver(channel, model::Events::MessageReceived.new(message: message))

  def group_contact = Contact.find_by(account: account, identifier: group.to_jid)

  def make_owner(inbox)
    Whatsapp::Groups::Enable.new(contact_inbox: inbox.contact_inboxes.find_by!(source_id: group.id)).perform
  end

  context 'when no inbox owns the group' do
    it 'files nothing, files no participant, and records that the inbox is in the group' do
      expect(deliver_message(member_channel, inbound('3EB0HID1'))).to eq(:ignored)

      expect(Message.count).to eq(0)
      expect(Conversation.count).to eq(0)
      expect(Contact.where(account: account, identifier: "#{author.lid}@lid")).to be_empty
      expect(member_inbox.contact_inboxes.find_by(source_id: group.id).group_last_activity_at).to be_present
    end

    it "records the inbox's own leave and rejoin without filing anybody" do
      deliver_message(member_channel, inbound('3EB0HID2'))
      row = member_inbox.contact_inboxes.find_by(source_id: group.id)

      deliver(member_channel, model::Events::GroupUpdated.new(group: group, actor: nil,
                                                              changes: model::Events::GroupUpdated::Changes.new(leave: [member_number])))
      expect(row.reload).to be_group_left

      deliver(member_channel, model::Events::GroupUpdated.new(group: group, actor: author,
                                                              changes: model::Events::GroupUpdated::Changes.new(join: [member_number])))
      expect(row.reload).not_to be_group_left
      expect(GroupMember.count).to eq(0)
    end

    it 'files again in an owner that left and rejoined the group' do
      deliver_message(owner_channel, inbound('3EB0BACK1'))
      make_owner(owner_inbox)
      row = owner_inbox.contact_inboxes.find_by(source_id: group.id)
      row.mark_group_left!
      info = model::GroupInfo.new(group: group, subject: 'Equipe', participants: [])

      deliver(owner_channel, model::Events::GroupJoined.new(info: info))

      expect(row.reload).not_to be_group_left
      expect(described_class.new(inbox: owner_inbox, group_contact_inbox: row)).to be_filed
    end

    it 'files nothing from the history either' do
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: member_channel, messages: [inbound('3EB0HIST1')]).perform

      expect(Message.count).to eq(0)
    end
  end

  context 'when the inbox shows new groups automatically' do
    before { member_inbox.update!(whatsapp_groups_auto_show: true) }

    it "files a group's first message in a conversation of the inbox, which owns it now" do
      expect(deliver_message(member_channel, inbound('3EBAUTO1', timestamp: (20.seconds.ago.to_f * 1000).to_i))).to eq(:handled)

      expect(member_inbox.contact_inboxes.find_by!(source_id: group.id)).to be_group_owner
      expect(Message.find_by!(source_id: '3EBAUTO1').conversation.inbox_id).to eq(member_inbox.id)
    end

    it 'turns the group on here too, keeping its conversation in the inbox that already keeps it' do
      deliver_message(owner_channel, inbound('3EBAUTO2'))
      make_owner(owner_inbox)

      deliver_message(member_channel, inbound('3EBAUTO3'))

      expect(member_inbox.contact_inboxes.find_by!(source_id: group.id)).to be_group_shown
      expect(Message.find_by!(source_id: '3EBAUTO3').conversation.inbox_id).to eq(owner_inbox.id)
    end

    # Offline when the group was created, the inbox learns of it from the gap the import fills.
    it 'shows a new group from the messages the inbox missed while offline, and not from its archive' do
      old = inbound('3EBARCH1', timestamp: (5.days.ago.to_f * 1000).to_i)
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: member_channel, messages: [old], watermark: 3.days.ago).perform
      expect(member_inbox.contact_inboxes.find_by!(source_id: group.id)).to be_group_hidden

      # Two slices of the same gap, the newer one imported first.
      [inbound('3EBGAP2', timestamp: (1.hour.ago.to_f * 1000).to_i), inbound('3EBGAP1', timestamp: (2.hours.ago.to_f * 1000).to_i)].each do |slice|
        Whatsapp::Session::Inbound::HistoryImporter.new(channel: member_channel, messages: [slice], watermark: 3.days.ago).perform
      end

      expect(member_inbox.contact_inboxes.find_by!(source_id: group.id)).to be_group_owner
      gap = Message.where(source_id: %w[3EBGAP1 3EBGAP2])
      expect(gap.count).to eq(2)
      expect(gap.pluck(:conversation_id).uniq.size).to eq(1)
    end
  end

  context 'when another inbox owns the group' do
    before do
      deliver_message(member_channel, inbound('3EB0SEEN'))
      deliver_message(owner_channel, inbound('3EB0SEEN'))
      make_owner(owner_inbox)
    end

    it "files the message in the owner's conversation and nowhere else" do
      expect(deliver_message(member_channel, inbound('3EB0REL1'))).to eq(:handled)

      message = Message.find_by(source_id: '3EB0REL1')
      expect(message.inbox).to eq(owner_inbox)
      expect(message.sender.identifier).to eq("#{author.lid}@lid")
      expect(message.content_attributes[Whatsapp::Groups::Admission::DELIVERED_BY]).to eq(member_inbox.id)
      expect(member_inbox.conversations).to be_empty
    end

    it 'files a message both inboxes deliver once' do
      deliver_message(member_channel, inbound('3EB0TWICE'))

      expect(deliver_message(owner_channel, inbound('3EB0TWICE'))).to eq(:duplicate)
      expect(deliver_message(member_channel, inbound('3EB0TWICE'))).to eq(:duplicate)
      expect(Message.where(source_id: '3EB0TWICE').count).to eq(1)
    end

    it "files what the member's phone typed as sent through the member's number" do
      deliver_message(member_channel, inbound('3EB0MINE', from_me: true, sender: nil))

      message = Message.find_by(source_id: '3EB0MINE')
      expect(message).to be_outgoing
      expect(message.sender).to be_nil
      expect(message.sent_via_inbox_id).to eq(member_inbox.id)
    end

    it "files what the member's number wrote, delivered by the owner, as sent through the member's number" do
      member_number = model::Party.new(phone: member_channel.phone_number.delete('+'), lid: nil, push_name: nil)
      deliver_message(owner_channel, inbound('3EB0BYMEMBER', sender: member_number))

      message = Message.find_by(source_id: '3EB0BYMEMBER')
      expect(message).to be_outgoing
      expect(message.sender).to be_nil
      expect(message.sent_via_inbox_id).to eq(member_inbox.id)
    end

    it "files what the owner's number wrote as the owner's own message" do
      owner_number = model::Party.new(phone: owner_channel.phone_number.delete('+'), lid: nil, push_name: nil)
      deliver_message(member_channel, inbound('3EB0BYOWNER', sender: owner_number))

      message = Message.find_by(source_id: '3EB0BYOWNER')
      expect(message).to be_outgoing
      expect(message.sender).to be_nil
    end

    it 'applies an edit the member inbox reports' do
      deliver_message(member_channel, inbound('3EB0EDIT', text: 'antes'))

      deliver(member_channel, model::Events::MessageEdited.new(chat: group, sender: author, message_id: '3EB0EDIT',
                                                               content: model::Content::Text.new(body: 'depois')))

      expect(Message.find_by(source_id: '3EB0EDIT').content).to eq('depois')
    end

    it 'lands a reaction the member inbox reports on the target in the owner' do
      deliver_message(member_channel, inbound('3EB0TARGET'))

      deliver(member_channel, model::Events::MessageReaction.new(id: '3EB0REACT', chat: group, sender: author, from_me: false,
                                                                 target_id: '3EB0TARGET', emoji: '👍', timestamp: reaction_time))

      reaction = Message.find_by(source_id: '3EB0REACT')
      expect(reaction.conversation).to eq(Message.find_by(source_id: '3EB0TARGET').conversation)
      expect(reaction.inbox).to eq(owner_inbox)
    end

    # Reactions are kept one per reactor: the owner's number and the member's number reacting to
    # the same message are two reactions, and one taken back leaves the other.
    it "keeps the reactions of two of the account's numbers to the same message apart" do
      deliver_message(member_channel, inbound('3EB0TGTBOTH'))
      react = lambda do |channel, id, emoji|
        deliver(channel, model::Events::MessageReaction.new(id: id, chat: group, sender: nil, from_me: true, target_id: '3EB0TGTBOTH',
                                                            emoji: emoji, timestamp: reaction_time))
      end

      react.call(owner_channel, '3EB0OWNREACT', '👍')
      react.call(member_channel, '3EB0MEMREACT', '❤️')
      react.call(member_channel, '3EB0MEMUNREACT', '')

      owner_reaction = Message.find_by!(source_id: '3EB0OWNREACT')
      expect(owner_reaction.content).to eq('👍')
      expect(owner_reaction.content_attributes['deleted']).to be_blank
    end

    # A reaction the old owner's phone made moves with the conversation, and stays that number's.
    it "keeps the old owner's reaction when the conversation moves and the new owner reacts too" do
      deliver_message(member_channel, inbound('3EB0TGTMOVE'))
      react = lambda do |channel, id, emoji|
        deliver(channel, model::Events::MessageReaction.new(id: id, chat: group, sender: nil, from_me: true, target_id: '3EB0TGTMOVE',
                                                            emoji: emoji, timestamp: reaction_time))
      end
      react.call(owner_channel, '3EB0OLDOWNER', '👍')
      make_owner(member_inbox)
      Whatsapp::Groups::Disable.new(contact_inbox: owner_inbox.contact_inboxes.find_by!(source_id: group.id)).perform

      react.call(member_channel, '3EB0NEWOWNER', '❤️')

      expect(Message.find_by!(source_id: '3EB0OLDOWNER').content).to eq('👍')
      expect(Message.find_by!(source_id: '3EB0NEWOWNER').content).to eq('❤️')
    end

    # It proves the member was listening, not the owner: counted, the owner's history import
    # would file what it missed during its own outage as archive.
    it "keeps a relayed reaction out of the owner's coverage" do
      deliver_message(member_channel, inbound('3EB0TGTCOV'))
      deliver(member_channel, model::Events::MessageReaction.new(id: '3EB0REACTCOV', chat: group, sender: author, from_me: false,
                                                                 target_id: '3EB0TGTCOV', emoji: '👍', timestamp: reaction_time))

      expect(Message.find_by(source_id: '3EB0REACTCOV').inbox).to eq(owner_inbox)
      expect(Whatsapp::Session::Inbound::Coverage.watermark(owner_inbox)).to be_nil
    end

    it 'keeps no history sent while the group was hidden, even through the owner' do
      sent_before = (1.hour.ago.to_f * 1000).to_i
      sent_after = (1.minute.from_now.to_f * 1000).to_i
      messages = [inbound('3EB0OLD', timestamp: sent_before), inbound('3EB0NEW', timestamp: sent_after)]
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: owner_channel, messages: messages).perform

      expect(Message.find_by(source_id: '3EB0OLD')).to be_nil
      expect(Message.find_by(source_id: '3EB0NEW')).to be_present
    end

    it "marks a member's deletion of its own message as the contact's, keeping what was said" do
      deliver_message(member_channel, inbound('3EB0DEL', text: 'apagada', from_me: true, sender: nil))

      deliver(member_channel, model::Events::MessageRevoked.new(chat: group, sender: nil, message_id: '3EB0DEL', message_author: nil, by: 'self'))

      message = Message.find_by(source_id: '3EB0DEL')
      expect(message.deleted_by_contact).to be(true)
      expect(message.content).to eq('apagada')
    end

    it "keeps the owner's own message when a member admin deletes it" do
      owner_number = model::Party.new(phone: owner_channel.phone_number.delete('+'), lid: nil, push_name: nil)
      deliver_message(member_channel, inbound('3EB0OWNMSG', text: 'do dono', sender: owner_number))

      deliver(member_channel, model::Events::MessageRevoked.new(chat: group, sender: author, message_id: '3EB0OWNMSG', message_author: nil,
                                                                by: 'contact'))

      message = Message.find_by(source_id: '3EB0OWNMSG')
      expect(message.deleted_by_contact).to be(true)
      expect(message.content).to eq('do dono')
    end

    # Revoked from the owner's own phone and relayed by the member: the message is wiped, and
    # still says which inbox received it, which the owner's history coverage reads.
    it "keeps the relay marker when the owner's phone revokes a relayed message" do
      owner_number = model::Party.new(phone: owner_channel.phone_number.delete('+'), lid: nil, push_name: nil)
      deliver_message(member_channel, inbound('3EB0OWNDEL', text: 'do dono', sender: owner_number))

      deliver(member_channel, model::Events::MessageRevoked.new(chat: group, sender: owner_number, message_id: '3EB0OWNDEL',
                                                                message_author: nil, by: 'contact'))

      message = Message.find_by(source_id: '3EB0OWNDEL')
      expect(message.content_attributes).to include('deleted' => true, described_class::DELIVERED_BY => member_inbox.id)
    end

    it 'files no live message sent while the group was hidden, however late it arrives' do
      sent_before = ((owner_inbox.contact_inboxes.find_by(source_id: group.id).group_filed_since - 1.minute).to_f * 1000).to_i

      expect(deliver_message(member_channel, inbound('3EB0LATELIVE', timestamp: sent_before))).to eq(:ignored)
      expect(Message.find_by(source_id: '3EB0LATELIVE')).to be_nil
    end

    it "applies a member's edit to the owner's copy, not to a copy the member kept from before" do
      deliver_message(member_channel, inbound('3EB0KEPT', text: 'antes'))
      retired = create(:conversation, account: account, inbox: member_inbox, contact: group_contact,
                                      contact_inbox: member_inbox.contact_inboxes.find_by(source_id: group.id), status: :resolved)
      create(:message, conversation: retired, account: account, inbox: member_inbox, source_id: '3EB0KEPT', content: 'antes')

      deliver(member_channel, model::Events::MessageEdited.new(chat: group, sender: author, message_id: '3EB0KEPT',
                                                               content: model::Content::Text.new(body: 'depois')))

      expect(owner_inbox.messages.find_by(source_id: '3EB0KEPT').content).to eq('depois')
    end

    it 'fetches a recovered file through the inbox whose delivery recovered it' do
      placeholder = model::Content::Unsupported.new(reason: 'undecryptable', detail: nil)
      deliver_message(member_channel, inbound('3EB0CLAIM', content: placeholder))

      deliver_message(owner_channel, inbound('3EB0CLAIM', text: 'legível pelo dono'))

      message = Message.find_by(source_id: '3EB0CLAIM')
      expect(message.content_attributes[described_class::DELIVERED_BY]).to be_nil
      expect(described_class.media_channel(message)).to eq(owner_channel)
    end

    it 'files a message whose provider sent no timestamp' do
      expect(deliver_message(member_channel, inbound('3EB0NOTIME', timestamp: nil))).to eq(:handled)
      expect(Message.find_by(source_id: '3EB0NOTIME').inbox).to eq(owner_inbox)
    end

    # The move keeps the group's boundary and its conversation: what was already filed moves
    # with it, and what never arrived is filed once, in the inbox it moved to.
    it 'files a message delivered across a move of the conversation once' do
      deliver_message(owner_channel, inbound('3EB0BEFORE'))
      make_owner(member_inbox)
      Whatsapp::Groups::Disable.new(contact_inbox: owner_inbox.contact_inboxes.find_by!(source_id: group.id)).perform

      expect(deliver_message(member_channel, inbound('3EB0BEFORE'))).to eq(:duplicate)
      expect(Message.where(source_id: '3EB0BEFORE').count).to eq(1)
      expect(deliver_message(member_channel, inbound('3EB0LATE'))).to eq(:handled)
      expect(member_inbox.messages.find_by(source_id: '3EB0LATE')).to be_present
    end

    it 'ignores a download failure another phone reports for a file this one delivered' do
      deliver_message(member_channel, inbound('3EB0FILE'))
      message = Message.find_by(source_id: '3EB0FILE')

      failure = model::Events::MediaDownloadFailed.new(chat: group, message_id: '3EB0FILE', reason: 'expired', recoverable: false)
      expect(deliver(owner_channel, failure)).to eq(:ignored)
      expect(message.reload.content_attributes['is_unsupported']).to be_falsey

      expect(deliver(member_channel, failure)).to eq(:handled)
      expect(message.reload.content_attributes['is_unsupported']).to be(true)
    end

    it "leaves the owner's unread state alone when a member phone reads the group" do
      deliver_message(member_channel, inbound('3EB0UNREAD'))
      conversation = Message.find_by(source_id: '3EB0UNREAD').conversation
      conversation.update_columns(agent_last_seen_at: 1.day.ago) # rubocop:disable Rails/SkipsModelValidations

      deliver(member_channel, model::Events::MessageReceipt.new(chat: group, message_ids: ['3EB0UNREAD'], type: 'read'))

      expect(conversation.reload.agent_last_seen_at).to be < 1.hour.ago
    end

    it "keeps an administrator's role when their message is relayed" do
      deliver_message(member_channel, inbound('3EB0ADM1'))
      member = GroupMember.find_by(group_contact: group_contact)
      member.update!(role: :admin)

      deliver_message(member_channel, inbound('3EB0ADM2'))

      expect(member.reload.role).to eq('admin')
    end

    it 'replaces a placeholder another member stored with the message once it is readable' do
      placeholder = model::Content::Unsupported.new(reason: 'undecryptable', detail: nil)
      deliver_message(member_channel, inbound('3EB0LATE', content: placeholder))

      expect(deliver_message(member_channel, inbound('3EB0LATE', text: 'agora legível'))).to eq(:handled)
      expect(Message.find_by(source_id: '3EB0LATE').content).to eq('agora legível')
    end

    it 'files no reaction made while the group was hidden, however late it arrives' do
      deliver_message(member_channel, inbound('3EB0TGT3'))
      made_before = ((owner_inbox.contact_inboxes.find_by(source_id: group.id).group_filed_since - 1.minute).to_f * 1000).to_i
      reaction = model::Events::MessageReaction.new(id: '3EB0OLDREACT', chat: group, sender: author, from_me: false,
                                                    target_id: '3EB0TGT3', emoji: '👍', timestamp: made_before)

      expect(deliver(member_channel, reaction)).to eq(:ignored)
      expect(Message.find_by(source_id: '3EB0OLDREACT')).to be_nil
    end

    it 'applies no roster snapshot from a member that joins a group another inbox owns' do
      info = model::GroupInfo.new(group: group, subject: 'Equipe',
                                  participants: [model::GroupInfo::Participant.new(party: model::Party.new(phone: '5541977776666'),
                                                                                   role: 'admin')])

      expect { deliver(member_channel, model::Events::GroupJoined.new(info: info)) }.not_to change(GroupMember, :count)
    end

    it 'waits for the reaction a relayed removal overtook' do
      deliver_message(member_channel, inbound('3EB0TGT2'))
      removal = model::Events::MessageReaction.new(id: '3EB0UNREACT', chat: group, sender: author, from_me: false,
                                                   target_id: '3EB0TGT2', emoji: '', timestamp: reaction_time)

      expect(deliver(member_channel, removal)).to eq(:deferred)
    end

    it "leaves the group's history to the owner" do
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: member_channel, messages: [inbound('3EB0HIST2')]).perform

      expect(Message.find_by(source_id: '3EB0HIST2')).to be_nil
    end

    it 'writes the activity line of a group event once, from the owner' do
      change = model::Events::GroupUpdated.new(group: group, actor: author, changes: model::Events::GroupUpdated::Changes.new(subject: 'Novo nome'))
      deliver(member_channel, change)
      deliver(owner_channel, change)

      expect(Message.where(message_type: :activity).count).to eq(1)
      expect(group_contact.reload.name).to eq('Novo nome')
    end
  end
end

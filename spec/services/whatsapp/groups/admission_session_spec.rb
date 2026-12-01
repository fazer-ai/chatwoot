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

  def inbound(id, text: 'oi grupo', from_me: false, sender: author)
    model::InboundMessage.new(id: id, chat: group, sender: sender, from_me: from_me, timestamp: 1_755_440_000_123,
                              content: model::Content::Text.new(body: text))
  end

  def deliver(channel, payload)
    Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(payload, epoch: 1, seq: 1))
  end

  def deliver_message(channel, message) = deliver(channel, model::Events::MessageReceived.new(message: message))

  def group_contact = Contact.find_by(account: account, identifier: group.to_jid)

  def make_owner(inbox)
    Whatsapp::Groups::OwnerChange.new(contact_inbox: inbox.contact_inboxes.find_by!(source_id: group.id)).perform
  end

  context 'when no inbox owns the group' do
    it 'files nothing, files no participant, and records that the inbox is in the group' do
      expect(deliver_message(member_channel, inbound('3EB0HID1'))).to eq(:ignored)

      expect(Message.count).to eq(0)
      expect(Conversation.count).to eq(0)
      expect(Contact.where(account: account, identifier: "#{author.lid}@lid")).to be_empty
      expect(member_inbox.contact_inboxes.find_by(source_id: group.id).group_last_activity_at).to be_present
    end

    it 'files nothing from the history either' do
      Whatsapp::Session::Inbound::HistoryImporter.new(channel: member_channel, messages: [inbound('3EB0HIST1')]).perform

      expect(Message.count).to eq(0)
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

    it "files the member phone's own message as that participant's" do
      deliver_message(member_channel, inbound('3EB0MINE', from_me: true, sender: nil))

      message = Message.find_by(source_id: '3EB0MINE')
      expect(message).to be_incoming
      expect(message.sender.phone_number).to eq(member_channel.phone_number)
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
                                                                 target_id: '3EB0TARGET', emoji: '👍', timestamp: 1_755_440_000_456))

      reaction = Message.find_by(source_id: '3EB0REACT')
      expect(reaction.conversation).to eq(Message.find_by(source_id: '3EB0TARGET').conversation)
      expect(reaction.inbox).to eq(owner_inbox)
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

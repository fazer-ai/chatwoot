require 'rails_helper'

# The session layer side of sending as a group's reply inbox (Whatsapp::Groups::SendAs): the
# native connector and uazapi.
RSpec.describe Whatsapp::Groups::SendAs do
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
  let(:member_number) { model::Party.new(phone: member_channel.phone_number.delete('+'), lid: nil, push_name: nil) }
  let(:group_contact) { Contact.find_by!(account: account, identifier: group.to_jid) }
  let(:conversation) { owner_inbox.conversations.find_by!(contact: group_contact) }
  let(:member_row) { member_inbox.contact_inboxes.find_by!(source_id: group.id) }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
    deliver(owner_channel, inbound('3EB0SEED1'))
    Whatsapp::Groups::OwnerChange.new(contact_inbox: owner_inbox.contact_inboxes.find_by!(source_id: group.id)).perform
    deliver(member_channel, inbound('3EB0SEED2'))
    Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).enable!
  end

  def inbound(id, from_me: false, sender: author)
    model::InboundMessage.new(id: id, chat: group, sender: sender, from_me: from_me, timestamp: (1.minute.from_now.to_f * 1000).to_i,
                              content: model::Content::Text.new(body: 'oi'))
  end

  def deliver(channel, message)
    Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(model::Events::MessageReceived.new(message: message),
                                                                                epoch: 1, seq: 1))
  end

  describe 'the echo of a reply sent as the member' do
    let!(:sent) do
      create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                       sent_via_inbox_id: member_inbox.id, content_attributes: { pending_source_id: '3EB0SENDAS1' })
    end

    it "is matched on the member's own delivery, filling the id the send had not stored" do
      expect { deliver(member_channel, inbound('3EB0SENDAS1', from_me: true, sender: member_number)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('3EB0SENDAS1')
    end

    it "is matched on the owner's delivery for an old row a retry reserved a fresh id on" do
      sent.update_columns(created_at: 3.days.ago) # rubocop:disable Rails/SkipsModelValidations

      expect { deliver(owner_channel, inbound('3EB0SENDAS1', sender: member_number)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('3EB0SENDAS1')
    end

    it "is matched on the owner's delivery, where it reads as the member's message, even after the role was taken away" do
      Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).disable!
      expect { deliver(owner_channel, inbound('3EB0SENDAS1', sender: member_number)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('3EB0SENDAS1')
    end
  end

  it "sends through the member's session and keeps the message in the owner's conversation" do
    message = create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                               sent_via_inbox_id: member_inbox.id)
    backends = {}
    allow(Whatsapp::Session::Registry).to receive(:backend_for) do |channel|
      backends[channel.id] ||= Whatsapp::Session::Backends::Fake.new(channel)
    end

    Whatsapp::Session::Outbound::MessageSender.new(message).perform

    expect(backends.keys).to eq([member_channel.id])
    expect(backends[member_channel.id].last_command.to.id).to eq(group.id)
    expect(message.reload.conversation).to eq(conversation)
  end

  # The contact's identifier and phone are editable; the group is the conversation's membership.
  it "sends to the group of the conversation's membership even when the contact's identifier was cleared" do
    group_contact.update_columns(identifier: nil, phone_number: '+5541977776666') # rubocop:disable Rails/SkipsModelValidations
    message = create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                               sent_via_inbox_id: member_inbox.id)
    fake = Whatsapp::Session::Backends::Fake.new(member_channel)
    allow(Whatsapp::Session::Registry).to receive(:backend_for).and_return(fake)

    Whatsapp::Session::Outbound::MessageSender.new(message).perform

    expect(fake.last_command.to).to have_attributes(kind: 'group', id: group.id)
  end

  it 'fails, sending nothing, when the member stopped being a reply inbox while the send was queued' do
    message = create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                               sent_via_inbox_id: member_inbox.id)
    Whatsapp::Groups::ReplyRole.new(contact_inbox: member_row).disable!
    allow(Whatsapp::Session::Registry).to receive(:backend_for)

    Whatsapp::SendOnWhatsappService.new(message: message).perform

    expect(Whatsapp::Session::Registry).not_to have_received(:backend_for)
    expect(message.reload.external_error).to eq(I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
  end

  # uazapi picks its own id: the owner's delivery carries it without the reservation, and can
  # arrive before the send response stores it.
  describe "the owner's delivery of a uazapi reply before its id is stored" do
    let!(:sent) do
      create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                       sent_via_inbox_id: member_inbox.id)
    end
    let(:lid_participant) { model::Party.new(phone: nil, lid: '998877665544332', push_name: 'Bia') }

    def send_through_member(provider_id)
      fake = Whatsapp::Session::Backends::Fake.new(member_channel)
      allow(fake).to receive(:send_message).and_return(model::SendResult.new(message_id: provider_id, timestamp: nil, client_ref: nil))
      allow(Whatsapp::Session::Registry).to receive(:backend_for).and_return(fake)
      Whatsapp::Session::Outbound::MessageSender.new(sent).perform
    end

    # A participant's message is never held back, let alone dropped, because a reply is in flight.
    it "files a participant's message at once while a send-as reply waits for its id" do
      expect(deliver(owner_channel, inbound('3EB0PARTICIPANT1', sender: lid_participant))).to eq(:handled)
      expect(conversation.messages.incoming.where(source_id: '3EB0PARTICIPANT1')).to exist
    end

    # uazapi picks its own id, so the owner may file the echo before the send stores it: the copy
    # goes once the id is known, leaving the agent's reply alone.
    it 'retires the incoming copy once the send stores the same id' do
      deliver(owner_channel, inbound('UAZAPIID0001', sender: member_number))
      expect(conversation.messages.incoming.where(source_id: 'UAZAPIID0001')).to exist

      send_through_member('UAZAPIID0001')

      expect(conversation.messages.where(source_id: 'UAZAPIID0001').pluck(:id)).to eq([sent.id])
    end

    # A shared-contact reply is one row per card under one id; the cards are not the echo.
    it "keeps the reply's other rows under the same id" do
      card = create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'card',
                              sent_via_inbox_id: member_inbox.id, source_id: 'UAZAPIID0003')

      send_through_member('UAZAPIID0003')

      expect(card.reload).to be_persisted
      expect(conversation.messages.where(source_id: 'UAZAPIID0003').pluck(:id)).to contain_exactly(sent.id, card.id)
    end

    it 'is read as a duplicate of the reply once the id is stored' do
      send_through_member('UAZAPIID0002')

      expect { deliver(owner_channel, inbound('UAZAPIID0002', sender: member_number)) }.not_to change(Message, :count)
    end
  end

  describe 'receipts' do
    let!(:sent) do
      create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                       sent_via_inbox_id: member_inbox.id, source_id: '3EB0SENDAS9', status: :sent)
    end

    def receipt(channel, type)
      Whatsapp::Session::Inbound::Dispatcher.dispatch(
        channel, model::Event.build(model::Events::MessageReceipt.new(chat: group, message_ids: [sent.source_id], type: type, participant: nil,
                                                                      error: nil, timestamp: nil))
      )
    end

    it 'moves the reply forward on the receipts of the number that sent it' do
      receipt(member_channel, 'delivered')

      expect(sent.reload.status).to eq('delivered')
    end

    # On the owner it is a member's message: the owner's phone reading it is not a recipient.
    it "ignores the owner's own read of it" do
      receipt(owner_channel, 'read')

      expect(sent.reload.status).to eq('sent')
    end
  end
end

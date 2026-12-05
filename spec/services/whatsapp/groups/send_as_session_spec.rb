require 'rails_helper'

# The session layer side of sending in a group as another member inbox (Whatsapp::Groups::SendAs):
# two native connector inboxes, and uazapi, which cannot send as one.
RSpec.describe Whatsapp::Groups::SendAs do
  let(:model) { Whatsapp::Session::Model }
  let(:account) { create(:account) }
  let(:owner_channel) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000001', provider: 'native', validate_provider_config: false,
                              sync_templates: false)
  end
  let(:member_channel) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000002', provider: 'native', validate_provider_config: false,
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
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups echo_by_reserved_id])
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
    deliver(owner_channel, inbound('3EB0SEED1'))
    Whatsapp::Groups::Enable.new(contact_inbox: owner_inbox.contact_inboxes.find_by!(source_id: group.id)).perform
    deliver(member_channel, inbound('3EB0SEED2'))
    # The group is on in the member inbox too: only those send.
    Whatsapp::Groups::Enable.new(contact_inbox: member_row).perform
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

    it "is matched on the owner's delivery, where it reads as the member's message, even after the number left the group" do
      member_row.mark_group_left!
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

  it 'fails, sending nothing, when the member left the group while the send was queued' do
    message = create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                               sent_via_inbox_id: member_inbox.id)
    member_row.mark_group_left!
    allow(Whatsapp::Session::Registry).to receive(:backend_for)

    Whatsapp::SendOnWhatsappService.new(message: message).perform

    expect(Whatsapp::Session::Registry).not_to have_received(:backend_for)
    expect(message.reload.external_error).to eq(I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
  end

  # A reply in flight never holds a participant's message back.
  it "files a participant's message at once while a send-as reply waits for its id" do
    create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi',
                     sent_via_inbox_id: member_inbox.id, content_attributes: { pending_source_id: '3EB0PENDING01' })
    lid_participant = model::Party.new(phone: nil, lid: '998877665544332', push_name: 'Bia')

    expect(deliver(owner_channel, inbound('3EB0PARTICIPANT1', sender: lid_participant))).to eq(:handled)
    expect(conversation.messages.incoming.where(source_id: '3EB0PARTICIPANT1')).to exist
  end

  # uazapi picks its own id, so the echo of a reply sent through it could not be told from a
  # participant's message until the send returned: nobody sends as it.
  it 'refuses to send as a provider that does not send under the reserved id' do
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for) do |channel|
      channel.provider == 'uazapi' ? %w[groups] : %w[groups echo_by_reserved_id]
    end
    uazapi_channel = create(:channel_whatsapp, account: account, phone_number: '+5541900000003', provider: 'uazapi',
                                               validate_provider_config: false, sync_templates: false)
    deliver(uazapi_channel, inbound('3EB0SEED3'))
    agent = create(:user, account: account, role: :agent)
    [owner_inbox, member_inbox, uazapi_channel.inbox].each { |inbox| create(:inbox_member, user: agent, inbox: inbox) }

    expect(described_class.attributes_for(user: agent, conversation: conversation, inbox_id: member_inbox.id, outgoing: true))
      .to eq(sent_via_inbox_id: member_inbox.id)
    expect { described_class.attributes_for(user: agent, conversation: conversation, inbox_id: uazapi_channel.inbox.id, outgoing: true) }
      .to raise_error(described_class::NotAllowed)
  end

  # Naming the number a group message was sent from is not sending as another number: a provider
  # that cannot send as one still replies through its own.
  it "keeps a reply through the conversation's own number allowed on a provider that does not send under the reserved id" do
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])
    reply = create(:message, conversation: conversation, inbox: owner_inbox, account: account, message_type: :outgoing, content: 'oi')

    expect(reply.sent_via_inbox_id).to eq(owner_inbox.id)
    expect(described_class.still_allowed?(reply)).to be(true)
    expect { described_class.check_sender!(user: nil, message: reply) }.not_to raise_error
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

require 'rails_helper'

# The session layer side of sending in a WhatsApp group (Whatsapp::Groups::SendAs): the group's
# conversation is kept in the account's system inbox, which has no number, so every reply names
# the inbox it leaves through. Two native connector inboxes, X and Y, and uazapi, which cannot
# send in a group since it does not send under the id this app reserves.
RSpec.describe Whatsapp::Groups::SendAs do
  let(:model) { Whatsapp::Session::Model }
  # The system inbox path, kept until the move to replicas (#1134) is rolled out everywhere.
  let(:account) { create(:account, settings: { 'whatsapp_group_replicas' => false }) }
  let(:channel_x) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000001', provider: 'native', validate_provider_config: false,
                              sync_templates: false)
  end
  let(:channel_y) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000002', provider: 'native', validate_provider_config: false,
                              sync_templates: false)
  end
  let(:inbox_x) { channel_x.inbox }
  let(:inbox_y) { channel_y.inbox }
  let(:group) { model::Address.group('120363041234567890') }
  let(:author) { model::Party.new(phone: '5541999990000', lid: '182736451928374', push_name: 'Ana Souza') }
  let(:number_y) { model::Party.new(phone: channel_y.phone_number.delete('+'), lid: nil, push_name: nil) }
  let(:group_contact) { Contact.find_by!(account: account, identifier: group.to_jid) }
  let(:conversation) { system_inbox.conversations.find_by!(contact: group_contact) }
  let(:row_y) { inbox_y.contact_inboxes.find_by!(source_id: group.id) }
  let(:admin) { create(:user, account: account, role: :administrator) }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups echo_by_reserved_id])
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
    deliver(channel_x, inbound('3EB0SEED1', at: 1.minute.ago))
    deliver(channel_y, inbound('3EB0SEED2', at: 1.minute.ago))
    Whatsapp::Groups::Enable.new(contact_inbox: inbox_x.contact_inboxes.find_by!(source_id: group.id)).perform
    Whatsapp::Groups::Enable.new(contact_inbox: row_y).perform
    # Turning the group on opens no conversation: the first message kept after it does.
    deliver(channel_x, inbound('3EB0OPEN'))
  end

  def system_inbox = Whatsapp::Groups::SystemInbox.find(account)

  def inbound(id, from_me: false, sender: author, at: 1.minute.from_now)
    model::InboundMessage.new(id: id, chat: group, sender: sender, from_me: from_me, timestamp: (at.to_f * 1000).to_i,
                              content: model::Content::Text.new(body: 'oi'))
  end

  def deliver(channel, message)
    Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(model::Events::MessageReceived.new(message: message),
                                                                                epoch: 1, seq: 1))
  end

  def outgoing(via:, **attrs)
    create(:message, { conversation: conversation, inbox: system_inbox, account: account, message_type: :outgoing, content: 'oi',
                       sender: admin, sent_via_inbox_id: via.id }.merge(attrs))
  end

  describe 'the echo of a reply sent through Y' do
    let!(:sent) { outgoing(via: inbox_y, content_attributes: { pending_source_id: '3EB0SENDAS1' }) }

    it "is matched on Y's own delivery, filling the id the send had not stored" do
      expect { deliver(channel_y, inbound('3EB0SENDAS1', from_me: true, sender: number_y)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('3EB0SENDAS1')
    end

    it "is matched on X's delivery for an old row a retry reserved a fresh id on" do
      sent.update_columns(created_at: 3.days.ago) # rubocop:disable Rails/SkipsModelValidations

      expect { deliver(channel_x, inbound('3EB0SENDAS1', sender: number_y)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('3EB0SENDAS1')
    end

    it "is matched on X's delivery, where it reads as Y's message, even after Y's number left the group" do
      row_y.mark_group_left!
      expect { deliver(channel_x, inbound('3EB0SENDAS1', sender: number_y)) }.not_to change(Message, :count)
      expect(sent.reload.source_id).to eq('3EB0SENDAS1')
    end
  end

  it "sends through Y's session and keeps the message in the group's conversation" do
    message = outgoing(via: inbox_y)
    backends = {}
    allow(Whatsapp::Session::Registry).to receive(:backend_for) do |channel|
      backends[channel.id] ||= Whatsapp::Session::Backends::Fake.new(channel)
    end

    Whatsapp::Session::Outbound::MessageSender.new(message).perform

    expect(backends.keys).to eq([channel_y.id])
    expect(backends[channel_y.id].last_command.to.id).to eq(group.id)
    expect(message.reload.conversation).to eq(conversation)
  end

  # The contact's identifier and phone are editable; the group is the conversation's membership.
  it "sends to the group of the conversation's membership even when the contact's identifier was cleared" do
    group_contact.update_columns(identifier: nil, phone_number: '+5541977776666') # rubocop:disable Rails/SkipsModelValidations
    message = outgoing(via: inbox_y)
    fake = Whatsapp::Session::Backends::Fake.new(channel_y)
    allow(Whatsapp::Session::Registry).to receive(:backend_for).and_return(fake)

    Whatsapp::Session::Outbound::MessageSender.new(message).perform

    expect(fake.last_command.to).to have_attributes(kind: 'group', id: group.id)
  end

  it "fails, sending nothing, when Y's number left the group while the send was queued" do
    message = outgoing(via: inbox_y)
    row_y.mark_group_left!
    allow(Whatsapp::Session::Registry).to receive(:backend_for)

    Whatsapp::SendOnWhatsappService.new(message: message).perform

    expect(Whatsapp::Session::Registry).not_to have_received(:backend_for)
    expect(message.reload.external_error).to eq(I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
  end

  # A reply in flight never holds a participant's message back.
  it "files a participant's message at once while a reply waits for its id" do
    outgoing(via: inbox_y, content_attributes: { pending_source_id: '3EB0PENDING01' })
    lid_participant = model::Party.new(phone: nil, lid: '998877665544332', push_name: 'Bia')

    expect(deliver(channel_x, inbound('3EB0PARTICIPANT1', sender: lid_participant))).to eq(:handled)
    expect(conversation.messages.incoming.where(source_id: '3EB0PARTICIPANT1')).to exist
  end

  # uazapi picks its own id, so the echo of a reply sent through it could not be told from a
  # participant's message until the send returned: no group message leaves through it.
  it 'refuses a provider that does not send under the reserved id' do
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for) do |channel|
      channel.provider == 'uazapi' ? %w[groups] : %w[groups echo_by_reserved_id]
    end
    uazapi_channel = create(:channel_whatsapp, account: account, phone_number: '+5541900000003', provider: 'uazapi',
                                               validate_provider_config: false, sync_templates: false)
    deliver(uazapi_channel, inbound('3EB0SEED3'))
    Whatsapp::Groups::Enable.new(contact_inbox: uazapi_channel.inbox.contact_inboxes.find_by!(source_id: group.id)).perform
    agent = create(:user, account: account, role: :agent)
    [inbox_x, inbox_y, uazapi_channel.inbox].each { |inbox| create(:inbox_member, user: agent, inbox: inbox) }

    expect(described_class.allowed?(actor: agent, conversation: conversation, inbox: inbox_y)).to be(true)
    expect(described_class.allowed?(actor: agent, conversation: conversation, inbox: uazapi_channel.inbox)).to be(false)
    expect(described_class.sendable_inboxes(user: agent, conversation: conversation)).to eq([inbox_x, inbox_y])
  end

  # There is no default number: a reply that names none is refused, whatever the providers.
  it 'refuses a reply that names no number' do
    reply = build(:message, conversation: conversation, inbox: system_inbox, account: account, message_type: :outgoing, content: 'oi',
                            sender: admin)

    expect(reply).not_to be_valid
    expect(reply.errors[:sent_via_inbox_id]).to include(I18n.t('errors.whatsapp.send_as_not_allowed'))
  end

  describe 'receipts' do
    let!(:sent) { outgoing(via: inbox_y, source_id: '3EB0SENDAS9', status: :sent) }

    def receipt(channel, type)
      Whatsapp::Session::Inbound::Dispatcher.dispatch(
        channel, model::Event.build(model::Events::MessageReceipt.new(chat: group, message_ids: [sent.source_id], type: type, participant: nil,
                                                                      error: nil, timestamp: nil))
      )
    end

    it 'moves the reply forward on the receipts of the number that sent it' do
      receipt(channel_y, 'delivered')

      expect(sent.reload.status).to eq('delivered')
    end

    # On X it is Y's message: X's phone reading it is not a recipient.
    it "ignores the other number's own read of it" do
      receipt(channel_x, 'read')

      expect(sent.reload.status).to eq('sent')
    end
  end
end

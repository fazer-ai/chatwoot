require 'rails_helper'

# The number a send goes out through is recorded on the message, so an edit or a delete of it
# later goes out through the same one (Whatsapp::Groups::SendingInbox).
RSpec.describe Whatsapp::SendOnWhatsappService do
  let(:account) { create(:account) }
  let(:old_channel) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000011', provider: 'native', validate_provider_config: false,
                              sync_templates: false)
  end
  let(:new_channel) do
    create(:channel_whatsapp, account: account, phone_number: '+5541900000012', provider: 'native', validate_provider_config: false,
                              sync_templates: false)
  end
  let(:group_contact) { create(:contact, account: account, identifier: ['120363000000000031', 'g.us'].join('@'), group_type: :group) }
  let(:row) { create(:contact_inbox, contact: group_contact, inbox: new_channel.inbox, source_id: '120363000000000031') }
  let(:conversation) do
    create(:conversation, account: account, inbox: new_channel.inbox, contact: group_contact, contact_inbox: row, group_type: :group)
  end

  # The job loaded the message before a move committed: it still names the old inbox, while its
  # conversation already reads the new one. A session provider sends through the message's own.
  it "records the inbox a session send goes out through, from the message's own snapshot" do
    message = create(:message, conversation: conversation, account: account, inbox: new_channel.inbox, message_type: :outgoing, content: 'oi')
    message.inbox_id = old_channel.inbox.id
    sender = instance_double(Whatsapp::Session::Outbound::MessageSender, perform: nil)
    allow(Whatsapp::Session::Outbound::MessageSender).to receive(:new).and_return(sender)
    allow(conversation).to receive(:can_reply?).and_return(true)

    described_class.new(message: message).perform

    expect(message.reload.sent_via_inbox_id).to eq(old_channel.inbox.id)
  end

  # The same interleaving across providers: the message still names a Baileys inbox while its
  # conversation moved to a native one. Choosing the provider and sending read the same snapshot.
  it 'sends and records through one inbox when the conversation moved to another provider' do
    baileys = create(:channel_whatsapp, account: account, phone_number: '+5541900000013', provider: 'baileys',
                                        validate_provider_config: false, sync_templates: false)
    message = create(:message, conversation: conversation, account: account, inbox: new_channel.inbox, message_type: :outgoing, content: 'oi')
    message.inbox_id = baileys.inbox.id
    senders = []
    allow_any_instance_of(Channel::Whatsapp).to receive(:send_message) { |channel, *| (senders << channel.inbox) && '3EB0MIX' } # rubocop:disable RSpec/AnyInstance

    described_class.new(message: message).perform

    expect(senders).to eq([baileys.inbox])
    expect(message.reload.sent_via_inbox_id).to eq(baileys.inbox.id)
  end
end

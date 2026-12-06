require 'rails_helper'

# What leaves for the provider from a WhatsApp group's conversation, kept in the system inbox
# (#1050): always the channel of the number the message names (M6), never the system inbox's own
# API channel, and nothing at all when that number can no longer send.
describe 'WhatsApp group outbound through the system inbox' do # rubocop:disable RSpec/DescribeClass
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:json) { { 'Content-Type' => 'application/json' } }

  before { group_on_in(inbox_x, inbox_y) }

  def outgoing(via:, content: 'resposta', **attrs)
    create(:message, { conversation: group_conversation, inbox: system_inbox, account: account, message_type: :outgoing,
                       content: content, sender: admin, sent_via_inbox_id: via&.id }.merge(attrs))
  end

  def stub_send(host, id)
    stub_request(:post, %r{#{host}\.baileys\.test/connections/\+?\d+/send-message})
      .to_return(status: 200, body: { data: { key: { id: id } } }.to_json, headers: json)
  end

  describe SendReplyJob do
    it '[A1] [A3] [A4] sends through the channel of the number the message names' do
      sent_x = stub_send('x', 'WA-X1')
      sent_y = stub_send('y', 'WA-Y1')

      described_class.perform_now(outgoing(via: inbox_y).id)

      expect(sent_y).to have_been_made.once
      expect(sent_x).not_to have_been_made
    end

    it '[A1] fails a group message written past the rule with no number, reaching no provider' do
      message = outgoing(via: inbox_x)
      message.update_columns(sent_via_inbox_id: nil) # rubocop:disable Rails/SkipsModelValidations

      described_class.perform_now(message.id)

      expect(message.reload).to be_failed
      expect(a_request(:post, /send-message/)).not_to have_been_made
    end

    it '[A2] treats a group message as one that is delivered, so a send that dies says so' do
      expect(described_class.delivers_message?(outgoing(via: inbox_x))).to be(true)
    end
  end

  describe Whatsapp::SendOnWhatsappService do
    it '[A6] fails a message whose number left the group while it was queued, with no provider call' do
      message = outgoing(via: inbox_y)
      row_in(inbox_y).mark_group_left!

      described_class.new(message: message).perform

      expect(message.reload).to be_failed
      expect(message.external_error).to eq(I18n.t('errors.whatsapp.send_as_no_longer_allowed'))
      expect(a_request(:post, /send-message/)).not_to have_been_made
    end

    it '[A6] fails a message whose group was turned off in that number while it was queued' do
      message = outgoing(via: inbox_y)
      group_off_in(inbox_y)

      described_class.new(message: message).perform

      expect(message.reload).to be_failed
      expect(a_request(:post, /send-message/)).not_to have_been_made
    end

    it "[A9] addresses the group's JID, which the system inbox's row holds" do
      to_group = stub_request(:post, %r{x\.baileys\.test/.*/send-message})
                 .with { |request| request.body.include?(group_jid) }
                 .to_return(status: 200, body: { data: { key: { id: 'WA-X2' } } }.to_json, headers: json)

      described_class.new(message: outgoing(via: inbox_x)).perform

      expect(group_conversation.contact_inbox.source_id).to eq(group_source_id)
      expect(to_group).to have_been_made.once
    end

    it '[A3] refuses a WhatsApp group contact conversation outside the system inbox' do
      stray = create(:conversation, account: account, inbox: inbox_x, contact: group_contact, contact_inbox: row_in(inbox_x),
                                    group_type: :group)
      message = create(:message, conversation: stray, inbox: inbox_x, account: account, message_type: :outgoing, content: 'x')

      described_class.new(message: message).perform

      expect(message.reload).to be_failed
      expect(a_request(:post, /send-message/)).not_to have_been_made
    end
  end

  describe Conversation, '#can_reply?' do
    it '[A5] is open while the group is kept, with no 24-hour window, and closed once it is off everywhere' do
      allow(Conversations::MessageWindowService).to receive(:new).and_call_original
      expect(group_conversation.can_reply?).to be(true)
      expect(Conversations::MessageWindowService).not_to have_received(:new)

      group_off_in(inbox_x)
      group_off_in(inbox_y)
      expect(group_conversation.reload.can_reply?).to be(false)
    end
  end

  describe Whatsapp::SplitReplyOrder do
    it "[A11] holds a split text by the sending number's channel, not the system inbox's" do
      message = outgoing(via: inbox_x, content_attributes: { Whatsapp::SplitReplyOrder::KEY => { 'id' => 'g1', 'part' => 2, 'parts' => 2 } })
      expect(described_class.holdable?(message)).to be(true)
    end
  end

  describe Messages::DeleteOnChannelJob do
    it '[A24] revokes through the channel of the number that sent it' do
      message = outgoing(via: inbox_y, source_id: 'WA-Y9')
      revoked = stub_request(:delete, %r{y\.baileys\.test/connections/\+?\d+/messages}).to_return(status: 200, body: {}.to_json, headers: json)

      described_class.perform_now(message.id)

      expect(revoked).to have_been_made.once
      expect(a_request(:delete, /x\.baileys\.test/)).not_to have_been_made
    end
  end

  describe Whatsapp::Groups::Admission, '.media_channel' do
    it '[A32] fetches from the inbox that delivered, else the sending number, never the system inbox' do
      delivered = group_conversation.messages.incoming.first
      expect(described_class.media_channel(delivered)).to be_a(Channel::Whatsapp)

      message = outgoing(via: inbox_y)
      expect(described_class.media_channel(message)).to eq(channel_y)
    end
  end

  describe Contact, '#group_channel' do
    it "[A37] is a real member inbox's channel, never the system inbox's" do
      expect(group_contact.group_channel).to be_a(Channel::Whatsapp)
    end
  end

  describe Whatsapp::ContactInfoRequestEligibilityService do
    it '[A7] [A40] never offers a contact info request in a group' do
      service = described_class.new(conversation: group_conversation, message: outgoing(via: inbox_x), delivery_mode: :interactive)
      expect(service.send(:whatsapp_cloud_channel?)).to be(false)
    end
  end
end

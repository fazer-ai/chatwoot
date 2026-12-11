require 'rails_helper'

# Since #1138 a WhatsApp group is answered only in its replica of each inbox, through that inbox's own
# number, and its reply is addressed to the group the replica's membership names
# (Whatsapp::Groups::SendAs).
describe Whatsapp::Groups::SendAs do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:agent) { agent_of(inbox_x, inbox_y) }
  let(:json) { { 'Content-Type' => 'application/json' } }
  let(:replica) { replica_in(inbox_y) }
  let(:message) do
    create(:message, conversation: replica, inbox: inbox_y, account: account, message_type: :outgoing, content: 'oi', sender: agent)
  end

  before { group_on_in(inbox_x, inbox_y) }

  def replica_in(inbox)
    deliver(inbox, group_message("IN#{inbox.id}", at: 40.seconds.from_now))
    Conversation.find_by!(inbox: inbox, contact: group_contact, group_type: :group)
  end

  def send_to_y(id)
    stub_request(:post, %r{y\.baileys\.test/connections/\+?5511900000002/send-message})
      .to_return(status: 200, body: { data: { key: { id: id } } }.to_json, headers: json)
  end

  describe '.reply_open' do
    it 'opens a replica whose inbox is in the group with the group on' do
      expect(described_class.reply_open(replica)).to be(true)
    end

    it 'closes a group contact conversation in a WhatsApp inbox that is not a replica' do
      legacy = create(:conversation, account: account, inbox: inbox_y, contact: group_contact, contact_inbox: row_in(inbox_y))
      expect(legacy.reload).not_to be_group_type_group

      expect(described_class.reply_open(legacy)).to be(false)
    end

    it 'closes a conversation kept in the system inbox' do
      row = Whatsapp::Groups::SystemInbox.row_for!(group_contact)
      kept = create(:conversation, account: account, inbox: row.inbox, contact: group_contact, contact_inbox: row, group_type: :group)

      expect(described_class.reply_open(kept)).to be(false)
    end

    it 'answers nothing for a conversation that is not a group contact' do
      expect(described_class.reply_open(create(:conversation, account: account, inbox: inbox_y))).to be_nil
    end
  end

  describe 'sending' do
    it "goes out through the replica's own number and stays in the replica" do
      sent = send_to_y('SENT1')
      other = stub_request(:post, %r{x\.baileys\.test/.*/send-message})

      Whatsapp::SendOnWhatsappService.new(message: message).perform

      expect(sent).to have_been_made.once
      expect(other).not_to have_been_made
      expect(message.reload).to have_attributes(source_id: 'SENT1', conversation_id: replica.id, sent_via_inbox_id: nil)
    end

    # A group contact can carry a phone number too; the reply still goes to the group, never to a
    # private chat with that number.
    it 'sends to the group JID even when the group contact has a phone number' do
      group_contact.update_columns(phone_number: '+5511977776666') # rubocop:disable Rails/SkipsModelValidations
      to_group = send_to_y('SENT2').with { |request| request.body.include?(group_jid) }

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(to_group).to have_been_made.once
      expect(a_request(:post, /send-message/).with { |request| request.body.include?('5511977776666@s.whatsapp.net') }).not_to have_been_made
    end

    it 'fails, sending nothing, when the membership holds a phone instead of the group id' do
      message.conversation.contact_inbox.update_columns(source_id: '5511977776666') # rubocop:disable Rails/SkipsModelValidations
      sent = stub_request(:post, /send-message/)

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(sent).not_to have_been_made
      expect(message.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.group_address_unknown'))
    end

    it "fails, sending nothing, when the membership holds another group's id" do
      create(:contact, account: account, identifier: ['120363000000000092', 'g.us'].join('@'), group_type: :group)
      message.conversation.contact_inbox.update_columns(source_id: '120363000000000092') # rubocop:disable Rails/SkipsModelValidations
      sent = stub_request(:post, /send-message/)

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(sent).not_to have_been_made
      expect(message.reload).to have_attributes(status: 'failed', external_error: I18n.t('errors.whatsapp.group_address_unknown'))
    end

    it 'fails, sending nothing, when the number left the group while the send was queued' do
      message
      row_in(inbox_y).update!(group_left_at: Time.current)
      sent = stub_request(:post, /send-message/)

      Whatsapp::SendOnWhatsappService.new(message: message.reload).perform

      expect(sent).not_to have_been_made
      expect(message.reload.status).to eq('failed')
    end

    it 'sends nothing once groups are switched off' do
      message
      sent = stub_request(:post, /send-message/)

      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') { Whatsapp::SendOnWhatsappService.new(message: message.reload).perform }

      expect(sent).not_to have_been_made
      expect(message.reload.status).to eq('failed')
    end
  end
end

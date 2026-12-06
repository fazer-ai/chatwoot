require 'rails_helper'

describe Whatsapp::BaileysHandlers::GroupsActivity do
  include_context 'with groups kept by the inbox that sees them first'

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  let(:webhook_verify_token) { 'valid_token' }
  let!(:whatsapp_channel) do
    create(:channel_whatsapp,
           provider: 'baileys',
           provider_config: { webhook_verify_token: webhook_verify_token },
           validate_provider_config: false,
           received_messages: false)
  end
  let(:inbox) { whatsapp_channel.inbox }
  let(:group_jid) { '123456789@g.us' }
  let(:group_source_id) { '123456789' }

  def perform(data)
    params = { webhookVerifyToken: webhook_verify_token, event: 'groups.activity', data: data }
    Whatsapp::IncomingMessageBaileysService.new(inbox: inbox, params: params).perform
  end

  def create_group_conversation
    contact = create(:contact, account: inbox.account, identifier: group_jid, group_type: :group, name: group_source_id)
    contact_inbox = create(:contact_inbox, inbox: inbox, contact: contact, source_id: group_source_id, group_enabled: true)
    # The group's conversation is kept in the account's system inbox, not in the inbox that delivers.
    system_row = Whatsapp::Groups::SystemInbox.row_for!(contact)
    conversation = create(:conversation, account: inbox.account, inbox: system_row.inbox, contact: contact,
                                         contact_inbox: system_row, group_type: :group, status: :open)
    [conversation, contact, contact_inbox]
  end

  describe 'existing group conversation' do
    it 'updates last_activity_at on the conversation' do
      conversation, = create_group_conversation
      original_activity = conversation.last_activity_at

      travel_to 1.minute.from_now do
        perform([{ jid: group_jid }])
        expect(conversation.reload.last_activity_at).to be > original_activity
      end
    end

    it 'enqueues SyncGroupJob in soft mode for the contact' do
      _conversation, contact, = create_group_conversation
      perform([{ jid: group_jid }])
      expect(Contacts::SyncGroupJob).to have_been_enqueued.with(contact, soft: true)
    end
  end

  describe 'group that does not exist yet' do
    # The inbox's row and the group's row in the system inbox, where its one conversation is kept.
    it 'creates the group contact, its rows, and its conversation in the system inbox' do
      expect { perform([{ jid: group_jid }]) }
        .to change(Contact, :count).by(1)
        .and change(ContactInbox, :count).by(2)
        .and change(Conversation, :count).by(1)

      contact = Contact.find_by(identifier: group_jid, account: inbox.account)
      expect(contact).to be_present
      expect(contact.group_type).to eq('group')

      conversation = contact.conversations.last
      expect(conversation.group_type).to eq('group')
      expect(conversation.inbox).to eq(Whatsapp::Groups::SystemInbox.find(inbox.account))
    end

    it 'enqueues SyncGroupJob in soft mode for the new contact' do
      perform([{ jid: group_jid }])
      contact = Contact.find_by(identifier: group_jid, account: inbox.account)
      expect(Contacts::SyncGroupJob).to have_been_enqueued.with(contact, soft: true)
    end
  end

  describe 'skips invalid data' do
    it 'skips activities with blank jid' do
      expect { perform([{ jid: '' }]) }.not_to change(Conversation, :count)
    end

    it 'handles empty data gracefully' do
      expect { perform(nil) }.not_to raise_error
    end
  end
end

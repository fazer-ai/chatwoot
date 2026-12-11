require 'rails_helper'

# The inbox WhatsApp groups are kept in holds every group conversation of its account, so deleting it by accident
# (a console, a destroy_all, the inbox deletion job) would lose all of them (#1100). It goes only with its account.
# It has no name: it is never shown, and the whatsapp_groups_system column is what identifies it.
describe Inbox, '#destroy' do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  # A group the system inbox still holds, as the upgrade leaves one until it moves (#1138).
  before do
    [inbox_x, inbox_y].each_with_index { |inbox, index| deliver(inbox, group_message("SEED#{index}", at: 1.minute.ago)) }
    Whatsapp::Groups::SystemInbox.row_for!(group_contact)
    group_on_in(inbox_x, inbox_y)
  end

  it 'reads the system inbox as its account and keeps it valid with an empty stored name' do
    expect(system_inbox.read_attribute(:name)).to eq('')
    expect(system_inbox.name).to eq(account.name)
    expect(system_inbox).to be_valid
    expect(build(:inbox, account: account, name: '')).not_to be_valid
  end

  it 'reads no name even when an older process stored one after the migration' do
    system_inbox.update_columns(name: 'Grupos do WhatsApp') # rubocop:disable Rails/SkipsModelValidations

    expect(described_class.find(system_inbox.id).name).to eq(account.name)
  end

  describe 'the system inbox' do
    it 'refuses destroy with a clear error and keeps the group conversation' do
      inbox = system_inbox

      expect(inbox.destroy).to be(false)
      expect(inbox.errors.full_messages.join).to include('internal inbox')
      expect { inbox.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
      expect(described_class.exists?(inbox.id)).to be(true)
      expect(Conversation.exists?(group_conversation.id)).to be(true)
    end

    it 'refuses destroy_all over the account inboxes' do
      stub_request(:delete, %r{/connections/})
      described_class.where(account_id: account.id).destroy_all

      expect(described_class.exists?(system_inbox.id)).to be(true)
    end

    it 'refuses the inbox deletion job before it empties the inbox' do
      expect { DeleteObjectJob.perform_now(system_inbox) }.to raise_error(ActiveRecord::RecordNotDestroyed, /internal inbox/)
      expect(described_class.exists?(system_inbox.id)).to be(true)
      expect(Conversation.exists?(group_conversation.id)).to be(true)
    end
  end

  describe 'its API channel, whose deletion takes the inbox with it' do
    it 'refuses deleting the system inbox channel with a visible error' do
      channel = system_inbox.channel

      expect(channel.destroy).to be(false)
      expect(channel.errors.full_messages.join).to include('internal inbox')
      expect(Channel::Api.exists?(channel.id)).to be(true)
      expect(described_class.exists?(system_inbox.id)).to be(true)
    end

    it 'keeps deleting the channel of a real API inbox' do
      channel = create(:channel_api, account: account)
      create(:inbox, account: account, channel: channel)

      expect(channel.destroy).to be_truthy
      expect(Channel::Api.exists?(channel.id)).to be(false)
    end
  end

  it 'keeps deleting a real inbox' do
    inbox = create(:inbox, account: account)

    expect(inbox.destroy).to be_truthy
  end

  describe 'deleting the account' do
    it 'still deletes everything, the system inbox included' do
      inbox_id = system_inbox.id
      channel_id = system_inbox.channel_id
      conversation_id = group_conversation.id
      stub_request(:delete, %r{/connections/})

      perform_enqueued_jobs { DeleteObjectJob.perform_now(account) }

      expect(Account.exists?(account.id)).to be(false)
      expect(described_class.exists?(inbox_id)).to be(false)
      expect(Channel::Api.exists?(channel_id)).to be(false)
      expect(Conversation.exists?(conversation_id)).to be(false)
    end
  end
end

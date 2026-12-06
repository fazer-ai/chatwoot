require 'rails_helper'

# A WhatsApp group's one conversation is counted in the sidebar under every inbox the group is on
# in, and under no other (GroupAudience). The conversation is kept in the account's system inbox,
# which has no members. Turning the group on or off in an inbox recalculates the cached counts.
RSpec.describe 'Unread counts of a WhatsApp group' do # rubocop:disable RSpec/DescribeClass
  include_context 'with a group in two inboxes'

  let(:third_inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:third_row) { create(:contact_inbox, contact: group_contact, inbox: third_inbox, source_id: '120363000000000009') }
  let(:first_agent) { create(:user, account: account, role: :agent) }
  let(:second_agent) { create(:user, account: account, role: :agent) }
  let(:third_agent) { create(:user, account: account, role: :agent) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:store) { Conversations::UnreadCounts::Store }
  let(:conversation) { system_thread }

  before do
    account.enable_features!('conversation_unread_counts')
    create(:inbox_member, user: first_agent, inbox: first_inbox)
    create(:inbox_member, user: second_agent, inbox: second_inbox)
    create(:inbox_member, user: third_agent, inbox: third_inbox)
    third_row
    first_row.update!(group_enabled: true)
    second_row.update!(group_enabled: true)
    system_row.update!(group_filed_since: 1.day.ago)
    conversation.update!(agent_last_seen_at: 1.hour.ago)
    create(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :incoming, created_at: 5.minutes.ago)
  end

  after { store.clear_account!(account.id) }

  def counts(user) = Conversations::UnreadCounts::Counter.new(account: account, user: user).perform
  def disable(row) = Whatsapp::Groups::Disable.new(contact_inbox: row).perform
  def enable(row) = Whatsapp::Groups::Enable.new(contact_inbox: row).perform

  describe 'when the cache is built' do
    it 'counts the group under every inbox it is on in, and under no other' do
      expect(counts(second_agent)).to include(all_count: 1, inboxes: { second_inbox.id.to_s => 1 })
      expect(counts(first_agent)).to include(all_count: 1, inboxes: { first_inbox.id.to_s => 1 })
      expect(counts(third_agent)).to include(all_count: 0, inboxes: {})
    end

    it 'counts it once in a total over several inboxes' do
      result = counts(admin)

      expect(result[:inboxes]).to include(first_inbox.id.to_s => 1, second_inbox.id.to_s => 1)
      expect(result[:all_count]).to eq(1)
    end

    it 'counts it for administrators only once it is off everywhere, since they still see it' do
      first_row.update!(group_enabled: false)
      second_row.update!(group_enabled: false)

      expect(counts(admin)[:all_count]).to eq(1)
      expect(counts(first_agent)[:all_count]).to eq(0)
      expect(counts(second_agent)[:all_count]).to eq(0)
    end

    it 'counts it for no agent with groups switched off, since the system inbox has no members' do
      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
        expect(counts(second_agent)[:all_count]).to eq(0)
        expect(counts(first_agent)[:all_count]).to eq(0)
      end
    end
  end

  describe 'once the cache is ready' do
    before do
      counts(admin)
      conversation.update!(agent_last_seen_at: Time.current)
      Conversations::UnreadCounts::Refresher.new(conversation).perform
    end

    # The counts listener runs on the async dispatcher.
    def receive_message
      perform_enqueued_jobs do
        create(:message, account: account, inbox: conversation.inbox, conversation: conversation, message_type: :incoming)
      end
    end

    it 'adds a new unread message under every inbox the group is on in' do
      receive_message

      expect(counts(second_agent)[:inboxes]).to eq(second_inbox.id.to_s => 1)
      expect(counts(third_agent)[:all_count]).to eq(0)
    end

    it 'takes the group out of the count of an inbox it is turned off in' do
      receive_message

      disable(second_row)

      expect(counts(second_agent)[:all_count]).to eq(0)
      expect(counts(first_agent)[:all_count]).to eq(1)
    end

    it 'adds it to the count of an inbox it is turned on in' do
      receive_message

      enable(third_row)

      expect(counts(third_agent)[:inboxes]).to eq(third_inbox.id.to_s => 1)
    end

    it 'keeps counting it under the other inbox, with nothing moved, when one inbox turns it off' do
      receive_message

      disable(first_row)

      expect(conversation.reload.inbox_id).to eq(system_row.inbox_id)
      expect(counts(first_agent)[:all_count]).to eq(0)
      expect(counts(second_agent)[:inboxes]).to eq(second_inbox.id.to_s => 1)
      expect(counts(admin)[:all_count]).to eq(1)
    end

    it 'tells the members of an inbox the group was turned off in to read their counts again' do
      receive_message
      tokens = []
      allow(ActionCableBroadcastJob).to receive(:perform_later) do |members, event, *|
        tokens.concat(members) if event == Events::Types::CONVERSATION_UNREAD_COUNT_CHANGED
      end

      disable(second_row)

      expect(tokens).to include(second_agent.pubsub_token)
    end

    it 'takes a deleted group conversation out of every inbox it was counted in' do
      receive_message

      perform_enqueued_jobs { conversation.destroy! }

      expect(counts(second_agent)[:all_count]).to eq(0)
      expect(counts(admin)[:all_count]).to eq(0)
    end
  end
end

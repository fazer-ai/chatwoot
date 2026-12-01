require 'rails_helper'

RSpec.describe Whatsapp::Groups::OwnerChange do
  include_context 'with a group in two inboxes'

  it 'syncs the roster of a group nobody owned yet, once' do
    described_class.new(contact_inbox: first_row).perform

    expect(first_row.reload).to be_group_owner
    expect(Contacts::SyncGroupJob).to have_received(:perform_later).with(group_contact, channel: first_inbox.channel, reroute: true).once
  end

  it 'queues no roster sync while groups are turned off' do
    with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') { described_class.new(contact_inbox: first_row).perform }

    expect(first_row.reload).to be_group_owner
    expect(Contacts::SyncGroupJob).not_to have_received(:perform_later)
  end

  it "moves the previous owner's conversation and its history to the new owner" do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    message = create(:message, conversation: conversation, account: account, inbox: first_inbox)

    described_class.new(contact_inbox: second_row).perform

    expect(first_row.reload).to be_group_hidden
    expect(second_row.reload).to be_group_owner
    expect(conversation.reload.inbox).to eq(second_inbox)
    expect(conversation.contact_inbox).to eq(second_row)
    expect(message.reload.inbox).to eq(second_inbox)
    expect(Contacts::SyncGroupJob).not_to have_received(:perform_later)
  end

  it 'unassigns an agent who cannot see the new inbox' do
    first_row.update!(group_role: :owner)
    agent = create(:user, account: account, role: :agent)
    create(:inbox_member, user: agent, inbox: first_inbox)
    conversation = thread_in(first_row)
    conversation.update!(assignee: agent)

    described_class.new(contact_inbox: second_row).perform

    expect(conversation.reload.assignee).to be_nil
  end

  it 'marks since when a group that was hidden is filed, and carries it along a move' do
    freeze_time do
      described_class.new(contact_inbox: first_row).perform

      expect(first_row.reload.group_filed_since).to eq(Time.current)
    end
    since = first_row.reload.group_filed_since

    travel(1.hour) { described_class.new(contact_inbox: second_row).perform }

    expect(second_row.reload.group_filed_since).to eq(since)
  end

  it 'retries under the new owner when the owner changed before its lock was held' do
    first_row.update!(group_role: :owner)
    attempts = 0
    allow(Whatsapp::Groups::Admission).to receive(:locked_owner).and_wrap_original do |original, expected, contact, &block|
      attempts += 1
      if attempts == 1
        expected.update!(group_role: :hidden)
        second_row.update!(group_role: :owner)
      end
      original.call(expected, contact, &block)
    end

    described_class.new(contact_inbox: first_row).perform

    expect(attempts).to eq(2)
    expect(first_row.reload).to be_group_owner
    expect(second_row.reload).to be_group_hidden
  end

  it 'starts a new boundary when the group moves away from an owner that had left it' do
    first_row.update!(group_role: :owner, group_filed_since: 2.days.ago)
    first_row.mark_group_left!

    freeze_time do
      described_class.new(contact_inbox: second_row).perform

      expect(second_row.reload.group_filed_since).to eq(Time.current)
    end
  end

  it 'starts a new boundary when an owner that had left comes back' do
    first_row.update!(group_role: :owner, group_filed_since: 2.days.ago)
    first_row.mark_group_left!

    freeze_time do
      first_row.mark_group_rejoined!

      expect(first_row.reload.group_filed_since).to eq(Time.current)
    end
  end

  it 'refuses an inbox whose number left the group' do
    first_row.mark_group_left!

    expect { described_class.new(contact_inbox: first_row).perform }.to raise_error(Whatsapp::Groups::OwnerChange::NotAMember)
    expect(first_row.reload).to be_group_hidden
  end

  it 'drops a bot the new inbox does not use and keeps one it does' do
    first_row.update!(group_role: :owner)
    bot = create(:agent_bot, account: account)
    create(:agent_bot_inbox, agent_bot: bot, inbox: first_inbox)
    conversation = thread_in(first_row)
    conversation.update_columns(assignee_agent_bot_id: bot.id, ai_assignee_type: 'AgentBot') # rubocop:disable Rails/SkipsModelValidations

    described_class.new(contact_inbox: second_row).perform
    expect(conversation.reload.assignee_agent_bot_id).to be_nil

    conversation.update_columns(assignee_agent_bot_id: bot.id, ai_assignee_type: 'AgentBot') # rubocop:disable Rails/SkipsModelValidations
    described_class.new(contact_inbox: first_row).perform
    expect(conversation.reload.assignee_agent_bot_id).to eq(bot.id)
  end

  it 'drops a bot that is configured but switched off in the new inbox' do
    first_row.update!(group_role: :owner)
    bot = create(:agent_bot, account: account)
    create(:agent_bot_inbox, agent_bot: bot, inbox: first_inbox)
    create(:agent_bot_inbox, agent_bot: bot, inbox: second_inbox, status: :inactive)
    conversation = thread_in(first_row)
    conversation.update_columns(assignee_agent_bot_id: bot.id, ai_assignee_type: 'AgentBot') # rubocop:disable Rails/SkipsModelValidations

    described_class.new(contact_inbox: second_row).perform

    expect(conversation.reload.assignee_agent_bot_id).to be_nil
  end

  it 'edits and deletes what the old number sent through that number after a move' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    sent_before = create(:message, conversation: conversation, account: account, inbox: first_inbox, message_type: :outgoing,
                                   source_id: '3EB0BEFORE')
    received = create(:message, conversation: conversation, account: account, inbox: first_inbox, message_type: :incoming)

    described_class.new(contact_inbox: second_row).perform
    sent_after = create(:message, conversation: conversation.reload, account: account, inbox: second_inbox, message_type: :outgoing,
                                  source_id: '3EB0AFTER', sent_via_inbox_id: second_inbox.id)

    expect(Whatsapp::Groups::SendingInbox.for(sent_before.reload)).to eq(first_inbox)
    expect(Whatsapp::Groups::SendingInbox.for(received.reload)).to eq(second_inbox)
    expect(Whatsapp::Groups::SendingInbox.for(sent_after)).to eq(second_inbox)

    described_class.new(contact_inbox: first_row).perform
    expect(Whatsapp::Groups::SendingInbox.for(sent_before.reload)).to eq(first_inbox)
    expect(Whatsapp::Groups::SendingInbox.for(sent_after.reload)).to eq(second_inbox)
  end

  # The routing must come from the server: the conversations API takes additional_attributes
  # from the client as they come.
  it 'never routes an edit or a delete by what a client wrote on the conversation' do
    conversation = thread_in(first_row)
    conversation.update!(additional_attributes: { 'group_previous_senders' => [{ 'inbox_id' => second_inbox.id, 'through_message_id' => 10**9 }] })
    message = create(:message, conversation: conversation, account: account, inbox: first_inbox, message_type: :outgoing, source_id: '3EB0OWN')

    expect(Whatsapp::Groups::SendingInbox.for(message)).to eq(first_inbox)
  end

  it 'sends a reply queued before the move, and later edits it, through the new owner' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    queued = create(:message, conversation: conversation, account: account, inbox: first_inbox, message_type: :outgoing, content: 'oi')

    described_class.new(contact_inbox: second_row).perform
    senders = []
    allow_any_instance_of(Channel::Whatsapp).to receive(:send_message) { |channel, *| (senders << channel.inbox) && '3EB0LATE' } # rubocop:disable RSpec/AnyInstance
    Whatsapp::SendOnWhatsappService.new(message: queued.reload).perform

    expect(senders).to eq([second_inbox])
    expect(Whatsapp::Groups::SendingInbox.for(queued.reload)).to eq(second_inbox)
  end

  it 'merges the media source into the row as it stands, so a delete landing meanwhile stays deleted' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    waiting = create(:message, conversation: conversation, account: account, inbox: first_inbox,
                               content_attributes: { 'pending_media' => { 'kind' => 'image' } })
    deleted_meanwhile = false
    # A read-then-write of the row is exactly what loses the delete: it lands between the two.
    allow_any_instance_of(Message).to receive(:update_columns).and_wrap_original do |original, *args| # rubocop:disable RSpec/AnyInstance
      Message.find(waiting.id).update!(content_attributes: { 'pending_media' => { 'kind' => 'image' }, 'deleted' => true })
      deleted_meanwhile = true
      original.call(*args)
    end

    described_class.new(contact_inbox: second_row).perform

    expect(waiting.reload.content_attributes).to include('pending_media_inbox' => first_inbox.id)
    expect(waiting.content_attributes['deleted']).to be(true) if deleted_meanwhile
  end

  it 'leaves a file that was already downloaded alone' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    downloaded = create(:message, conversation: conversation, account: account, inbox: first_inbox,
                                  content_attributes: { 'pending_media' => { 'kind' => 'image' } })
    downloaded.attachments.create!(account: account, file_type: :image, external_url: 'https://example.test/a.png')

    described_class.new(contact_inbox: second_row).perform

    expect(downloaded.reload.content_attributes).not_to have_key('pending_media_inbox')
  end

  it 'queues the search reindex with the move, so a refused queue rolls the move back' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    allow(ChatwootApp).to receive(:advanced_search_allowed?).and_return(true)
    allow(Whatsapp::Groups::ReindexJob).to receive(:perform_later).and_raise(Redis::CannotConnectError)

    expect { described_class.new(contact_inbox: second_row).perform }.to raise_error(Redis::CannotConnectError)
    expect(conversation.reload.inbox).to eq(first_inbox)
    expect(first_row.reload).to be_group_owner

    allow(Whatsapp::Groups::ReindexJob).to receive(:perform_later)
    described_class.new(contact_inbox: second_row.reload).perform
    expect(Whatsapp::Groups::ReindexJob).to have_received(:perform_later).with([conversation.id], second_inbox.id).twice
  end

  it 'deletes on WhatsApp through the number that sent the message' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    message = create(:message, conversation: conversation, account: account, inbox: first_inbox, message_type: :outgoing,
                               source_id: '3EB0SENT')
    described_class.new(contact_inbox: second_row).perform
    channels = []
    allow_any_instance_of(Channel::Whatsapp).to receive(:delete_message) { |channel, *| channels << channel } # rubocop:disable RSpec/AnyInstance

    Messages::DeleteOnChannelJob.perform_now(message.id)

    expect(channels).to eq([first_inbox.channel])
  end

  it 'starts a new boundary when the previous owner had stopped handling groups' do
    first_row.update!(group_role: :owner, group_filed_since: 1.week.ago)
    first_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

    freeze_time do
      described_class.new(contact_inbox: second_row).perform

      expect(second_row.reload.group_filed_since).to eq(Time.current)
    end
  end

  it 'refuses an inbox whose provider does not handle groups' do
    second_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

    expect { described_class.new(contact_inbox: second_row.reload).perform }.to raise_error(Whatsapp::Groups::OwnerChange::NotAMember)
    expect(second_row.reload).to be_group_hidden
  end

  it 'tells the unread counts which inbox the thread left' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    changes = []
    allow(Conversations::UnreadCounts::Notifier).to receive(:new).and_wrap_original do |original, moved, changed_attributes:|
      changes << changed_attributes
      original.call(moved, changed_attributes: changed_attributes)
    end

    described_class.new(contact_inbox: second_row).perform

    expect(changes).to include(a_hash_including('inbox_id' => [first_inbox.id, second_inbox.id]))
    expect(conversation.reload.inbox).to eq(second_inbox)
  end

  it 'keeps a file still waiting for its bytes fetched through the old inbox' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    waiting = create(:message, conversation: conversation, account: account, inbox: first_inbox,
                               content_attributes: { 'pending_media' => { 'kind' => 'image' } })

    described_class.new(contact_inbox: second_row).perform

    expect(waiting.reload.content_attributes['pending_media_inbox']).to eq(first_inbox.id)
  end

  it 'moves the scheduled follow-ups of a moved thread to the new inbox' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    scheduled = create(:scheduled_message, account: account, inbox: first_inbox, conversation: conversation)
    recurring = create(:recurring_scheduled_message, conversation: conversation)

    described_class.new(contact_inbox: second_row).perform

    expect(scheduled.reload.inbox).to eq(second_inbox)
    expect(recurring.reload.inbox).to eq(second_inbox)
  end

  it 'tells open dashboards about every conversation it moved' do
    first_row.update!(group_role: :owner)
    thread_in(first_row)
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original

    described_class.new(contact_inbox: second_row).perform

    expect(Rails.configuration.dispatcher).to have_received(:dispatch).with(Events::Types::CONVERSATION_UPDATED, any_args).at_least(:once)
  end

  it 'refuses a contact that is not a group' do
    person = create(:contact, account: account)
    row = create(:contact_inbox, contact: person, inbox: first_inbox)

    expect { described_class.new(contact_inbox: row).perform }.to raise_error(Whatsapp::Groups::OwnerChange::NotAGroup)
  end
end

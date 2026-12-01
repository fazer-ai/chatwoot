require 'rails_helper'

RSpec.describe Whatsapp::Groups::OwnerChange do
  include_context 'with a group in two inboxes'

  it 'syncs the roster of a group nobody owned yet, once' do
    described_class.new(contact_inbox: first_row).perform

    expect(first_row.reload).to be_group_owner
    expect(Contacts::SyncGroupJob).to have_received(:perform_later).with(group_contact, channel: first_inbox.channel, reroute: true).once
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

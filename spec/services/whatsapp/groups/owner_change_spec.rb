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

  # Nothing moves: the old thread keeps its history where it is, closed with a note, and the
  # group's next message opens a conversation in the new owner.
  it "closes the previous owner's thread with a note and leaves its history in place" do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row)
    message = create(:message, conversation: conversation, account: account, inbox: first_inbox)

    described_class.new(contact_inbox: second_row).perform

    expect(first_row.reload).to be_group_hidden
    expect(second_row.reload).to be_group_owner
    expect(conversation.reload).to have_attributes(status: 'resolved', inbox: first_inbox)
    expect(message.reload.inbox).to eq(first_inbox)
    note = conversation.messages.where(private: true).last
    expect(note.content).to include(second_inbox.name)
    expect(second_inbox.conversations).to be_empty
    expect(Contacts::SyncGroupJob).not_to have_received(:perform_later)
  end

  it 'resolves the old thread without what an agent resolving it would trigger' do
    first_row.update!(group_role: :owner)
    thread_in(first_row)
    allow(ActionCableListener.instance).to receive(:conversation_status_changed).and_call_original

    expect { described_class.new(contact_inbox: second_row).perform }.not_to have_enqueued_job(EventDispatcherJob)
    expect(ActionCableListener.instance).to have_received(:conversation_status_changed)
  end

  it 'files the group in the new owner only from the change on' do
    first_row.update!(group_role: :owner, group_filed_since: 2.days.ago)

    freeze_time do
      described_class.new(contact_inbox: second_row).perform

      expect(second_row.reload.group_filed_since).to eq(Time.current)
    end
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

  it 'refuses an inbox whose provider does not handle groups' do
    second_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

    expect { described_class.new(contact_inbox: second_row.reload).perform }.to raise_error(Whatsapp::Groups::OwnerChange::NotAMember)
    expect(second_row.reload).to be_group_hidden
  end

  it 'refuses a contact that is not a group' do
    person = create(:contact, account: account)
    row = create(:contact_inbox, contact: person, inbox: first_inbox)

    expect { described_class.new(contact_inbox: row).perform }.to raise_error(Whatsapp::Groups::OwnerChange::NotAGroup)
  end
end

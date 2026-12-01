require 'rails_helper'

RSpec.describe Whatsapp::Groups::OwnerBackfill do
  include_context 'with a group in two inboxes'

  it 'owns a group with a single thread where it is, and changes nothing else' do
    conversation = thread_in(first_row)

    described_class.new.perform

    expect(first_row.reload).to be_group_owner
    expect(second_row.reload).to be_group_hidden
    expect(conversation.reload).to be_open
  end

  it 'owns a group with threads in several inboxes where it was last active, and closes the others with a note' do
    stale = thread_in(first_row, last_activity_at: 2.days.ago)
    latest = thread_in(second_row, last_activity_at: 1.hour.ago)

    described_class.new.perform

    expect(second_row.reload).to be_group_owner
    expect(first_row.reload).to be_group_hidden
    expect(latest.reload).to be_open
    expect(stale.reload).to be_resolved
    note = stale.messages.where(private: true).last
    expect(note.content).to include(second_inbox.name, "##{latest.display_id}")
  end

  it 'leaves a group with no conversation hidden' do
    described_class.new.perform

    expect(ContactInbox.group_owner).to be_empty
  end

  it 'does not make an inbox that left the group the owner' do
    thread_in(first_row, last_activity_at: 2.days.ago)
    thread_in(second_row, last_activity_at: 1.hour.ago)
    second_row.mark_group_left!

    described_class.new.perform

    expect(first_row.reload).to be_group_owner
    expect(second_row.reload).to be_group_hidden
  end

  it 'closes the other threads without firing resolution side effects' do
    thread_in(first_row, last_activity_at: 2.days.ago)
    thread_in(second_row, last_activity_at: 1.hour.ago)
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original

    described_class.new.perform

    expect(Rails.configuration.dispatcher).not_to have_received(:dispatch).with(Events::Types::CONVERSATION_RESOLVED, any_args)
  end
end

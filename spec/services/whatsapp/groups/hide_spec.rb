require 'rails_helper'

RSpec.describe Whatsapp::Groups::Hide do
  include_context 'with a group in two inboxes'

  it 'resolves every open thread of the group and leaves no owner' do
    first_row.update!(group_role: :owner)
    conversation = thread_in(first_row, status: :pending)

    described_class.new(group_contact: group_contact).perform

    expect(conversation.reload).to be_resolved
    expect(ContactInbox.group_owner.where(contact: group_contact)).to be_empty
  end

  it 'leaves the group alone when the inbox the caller saw as owner no longer is' do
    second_row.update!(group_role: :owner)
    conversation = thread_in(second_row)

    described_class.new(group_contact: group_contact, expected_owner: first_row).perform

    expect(second_row.reload).to be_group_owner
    expect(conversation.reload).to be_open
  end

  it 'retries under the owner an activation set right before it took the row lock' do
    activated = false
    allow(Whatsapp::Groups::Admission).to receive(:ensure_owner!).and_wrap_original do |original, contact, expected|
      unless activated
        activated = true
        first_row.update!(group_role: :owner)
      end
      original.call(contact, expected)
    end
    conversation = thread_in(first_row)

    described_class.new(group_contact: group_contact).perform

    expect(first_row.reload).to be_group_hidden
    expect(conversation.reload).to be_resolved
  end

  it 'resolves without what an agent resolving it would trigger, such as a CSAT survey to the group' do
    first_row.update!(group_role: :owner)
    thread_in(first_row)
    allow(ActionCableListener.instance).to receive(:conversation_status_changed).and_call_original

    expect { described_class.new(group_contact: group_contact).perform }.not_to have_enqueued_job(EventDispatcherJob)
    expect(ActionCableListener.instance).to have_received(:conversation_status_changed)
  end
end

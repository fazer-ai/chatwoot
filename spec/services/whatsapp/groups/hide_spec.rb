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

  it 'resolves without what an agent resolving it would trigger, such as a CSAT survey to the group' do
    first_row.update!(group_role: :owner)
    thread_in(first_row)
    allow(ActionCableListener.instance).to receive(:conversation_status_changed).and_call_original

    expect { described_class.new(group_contact: group_contact).perform }.not_to have_enqueued_job(EventDispatcherJob)
    expect(ActionCableListener.instance).to have_received(:conversation_status_changed)
  end
end

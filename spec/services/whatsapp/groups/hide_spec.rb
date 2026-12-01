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
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original

    described_class.new(group_contact: group_contact).perform

    expect(Rails.configuration.dispatcher).not_to have_received(:dispatch).with(Events::Types::CONVERSATION_RESOLVED, any_args)
    expect(Rails.configuration.dispatcher).to have_received(:dispatch).with(Events::Types::CONVERSATION_UPDATED, any_args)
  end
end

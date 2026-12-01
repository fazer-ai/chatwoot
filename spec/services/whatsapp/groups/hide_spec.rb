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
end

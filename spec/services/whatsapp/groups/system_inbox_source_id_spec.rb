require 'rails_helper'

# The group's row in the system inbox addresses every reply and revoke, so it holds the group's id,
# taken from a member row that addresses the group. A row of the contact whose source id is a phone
# number addresses someone else.
describe Whatsapp::Groups::SystemInbox do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  before do
    [inbox_x, inbox_y].each_with_index { |inbox, index| deliver(inbox, group_message("SEED#{inbox.id}-#{index}", at: 1.minute.ago)) }
    row_in(inbox_x).update_columns(source_id: '5541999990000') # rubocop:disable Rails/SkipsModelValidations
  end

  # Since #1138 only the upgrade creates the row, for a group it still has to move to its replicas.
  it 'takes the group id from a row that addresses the group, not from the oldest row' do
    described_class.row_for!(group_contact)

    expect(described_class.row_for(group_contact).source_id).to eq(group_source_id)
  end

  it 'repairs a system row that holds an id addressing no group when the group is turned on again' do
    described_class.row_for!(group_contact).update_columns(source_id: '5541999990000') # rubocop:disable Rails/SkipsModelValidations

    Whatsapp::Groups::Enable.new(contact_inbox: row_in(inbox_y)).perform

    expect(described_class.row_for(group_contact).source_id).to eq(group_source_id)
  end
end

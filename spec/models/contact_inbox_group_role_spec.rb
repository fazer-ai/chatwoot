require 'rails_helper'

RSpec.describe ContactInbox do
  include_context 'with a group in two inboxes'

  it 'refuses a second owner for the same group' do
    first_row.update!(group_role: :owner)

    expect(second_row.update(group_role: :owner)).to be(false)
    expect(second_row.errors[:group_role]).to be_present
  end
end

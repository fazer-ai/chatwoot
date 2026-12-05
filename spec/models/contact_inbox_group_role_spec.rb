require 'rails_helper'

RSpec.describe ContactInbox do
  include_context 'with a group in two inboxes'

  it 'refuses a second owner for the same group' do
    first_row.update!(group_role: :owner)

    expect(second_row.update(group_role: :owner)).to be(false)
    expect(second_row.errors[:group_role]).to be_present
  end

  # An inbox either shows the group or does not: no third state to fall back to.
  it 'knows only hidden and owner' do
    expect(described_class.group_roles.keys).to eq(%w[hidden owner])
    expect { first_row.update(group_role: :reply) }.to raise_error(ArgumentError)
  end
end

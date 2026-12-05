require 'rails_helper'

RSpec.describe ContactInbox do
  include_context 'with a group in two inboxes'

  it 'refuses a second owner for the same group' do
    first_row.update!(group_role: :owner)

    expect(second_row.update(group_role: :owner)).to be(false)
    expect(second_row.errors[:group_role]).to be_present
  end

  # Off, on and keeping the conversation, or on: no reply role.
  it 'knows only hidden, owner and shown' do
    expect(described_class.group_roles.keys).to eq(%w[hidden owner shown])
    expect { first_row.update(group_role: :reply) }.to raise_error(ArgumentError)
  end

  it 'lets several inboxes have the group on' do
    first_row.update!(group_role: :owner)
    second_row.update!(group_role: :shown)

    expect(described_class.group_enabled).to contain_exactly(first_row, second_row)
  end
end

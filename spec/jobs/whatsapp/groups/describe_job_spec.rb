require 'rails_helper'

RSpec.describe Whatsapp::Groups::DescribeJob do
  include_context 'with a group in two inboxes'

  let(:metadata_url) { %r{/group-metadata} }

  # Groups can be turned off after the job was queued.
  it 'asks nothing while groups are turned off' do
    request = stub_request(:get, metadata_url)

    with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') { described_class.perform_now(first_row) }

    expect(request).not_to have_been_requested
  end

  it 'keeps the subject and the size of the group' do
    stub_request(:get, metadata_url).to_return(status: 200, body: { subject: 'Diretoria', size: 12 }.to_json,
                                               headers: { 'Content-Type' => 'application/json' })

    described_class.perform_now(first_row)

    expect(group_contact.reload.name).to eq('Diretoria')
    expect(group_contact.additional_attributes['group_size']).to eq(12)
  end

  # A lookup that only names a group must not mark the whole number disconnected.
  it 'leaves the connection alone when the group cannot be read' do
    first_inbox.channel.update_provider_connection!(connection: 'open')
    stub_request(:get, metadata_url).to_return(status: 404, body: { error: 'not found' }.to_json)

    expect { described_class.perform_now(first_row) }.not_to raise_error

    expect(first_inbox.channel.reload.provider_connection['connection']).to eq('open')
    expect(group_contact.reload.name).to eq('Equipe')
  end

  it 'asks nothing about a group the number has left since' do
    first_row.update!(group_left_at: Time.current)
    request = stub_request(:get, metadata_url)

    described_class.perform_now(first_row)

    expect(request).not_to have_been_requested
  end
end

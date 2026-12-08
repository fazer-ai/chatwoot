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

  # Baileys reports when the group was created as `creation`, in seconds; the tab orders by it.
  it 'keeps when WhatsApp says the group was created' do
    stub_request(:get, metadata_url).to_return(status: 200, body: { subject: 'Equipe', size: 3, creation: 1_700_000_000 }.to_json,
                                               headers: { 'Content-Type' => 'application/json' })

    described_class.perform_now(first_row)

    expect(group_contact.reload.additional_attributes['group_created_at']).to eq(1_700_000_000)
  end

  # The native connector reports `created_at` in milliseconds, like every timestamp on its wire.
  it 'keeps the creation the native connector reports, in seconds' do
    channel = create(:channel_whatsapp, account: account, provider: 'native', validate_provider_config: false, sync_templates: false)
    row = create(:contact_inbox, contact: group_contact, inbox: channel.inbox, source_id: '120363000000000009')
    info = Whatsapp::Session::Model::GroupInfo.new(group: Whatsapp::Session::Model::Address.group('120363000000000009'), subject: 'Equipe',
                                                   size: 4, created_at: 1_700_000_000_123)
    backend = instance_double(Whatsapp::Session::Backends::Fake, group_info: info)
    allow(Whatsapp::Session::Registry).to receive(:backend_for).and_return(backend)

    described_class.perform_now(row)

    expect(group_contact.reload.additional_attributes).to include('group_created_at' => 1_700_000_000, 'group_size' => 4)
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

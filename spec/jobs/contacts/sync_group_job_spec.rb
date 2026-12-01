require 'rails_helper'

RSpec.describe Contacts::SyncGroupJob do
  let(:account) { create(:account) }
  let(:owner_channel) { create(:channel_whatsapp, account: account, provider: 'native', validate_provider_config: false, sync_templates: false) }
  let(:member_channel) { create(:channel_whatsapp, account: account, provider: 'native', validate_provider_config: false, sync_templates: false) }

  let(:contact) do
    create(:contact, account: account, group_type: :group, identifier: '12345@g.us', additional_attributes: {})
  end
  let!(:owner_row) { create(:contact_inbox, contact: contact, inbox: owner_channel.inbox, source_id: '12345', group_role: :owner) }
  let(:service) { instance_double(Contacts::SyncGroupService, perform: contact) }

  # A session inbox owns a group only while its provider takes part in groups.
  before do
    allow(Contacts::SyncGroupService).to receive(:new).and_return(service)
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])
  end

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  describe '#perform' do
    # Groups can be turned off after the job was queued.
    it 'does nothing while groups are turned off' do
      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') { described_class.perform_now(contact, force: true) }

      expect(Contacts::SyncGroupService).not_to have_received(:new)
    end

    # The group's chat was busy (a history import holds it): the sync runs again later.
    it 'retries a sync whose group chat was busy' do
      allow(service).to receive(:perform).and_raise(Whatsapp::Session::Inbound::Locks::Busy, 'busy')

      expect { described_class.perform_now(contact, force: true) }.to have_enqueued_job(described_class)
    end

    it 'calls SyncGroupService when group_last_synced_at is nil' do
      described_class.perform_now(contact)

      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: false, channel: owner_channel)
    end

    it 'calls SyncGroupService when group_last_synced_at is older than 15 minutes' do
      contact.update!(additional_attributes: { 'group_last_synced_at' => 20.minutes.ago.to_i })

      described_class.perform_now(contact)

      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: false, channel: owner_channel)
    end

    it 'skips SyncGroupService when group_last_synced_at is within the last 15 minutes' do
      contact.update!(additional_attributes: { 'group_last_synced_at' => 5.minutes.ago.to_i })

      described_class.perform_now(contact)

      expect(Contacts::SyncGroupService).not_to have_received(:new)
    end

    it 'calls SyncGroupService when recently synced but force is true' do
      contact.update!(additional_attributes: { 'group_last_synced_at' => 5.minutes.ago.to_i })

      described_class.perform_now(contact, force: true)

      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: false, channel: owner_channel)
    end

    # The roster and the thread it writes to belong to the owner (Whatsapp::Groups::Admission),
    # whichever member inbox saw the event that asked for the sync.
    it "syncs through the group's owner whichever inbox asked" do
      described_class.perform_now(contact, soft: true, channel: member_channel, reroute: true)

      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: true, channel: owner_channel)
    end

    # Including one queued before `reroute` existed, which named the inbox a person asked through.
    it 'runs a request that names a channel only through that channel' do
      described_class.perform_now(contact, force: true, channel: member_channel)
      expect(Contacts::SyncGroupService).not_to have_received(:new)

      described_class.perform_now(contact, force: true, channel: owner_channel)
      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: false, channel: owner_channel)
    end

    it 'syncs nothing for a hidden group' do
      owner_row.update!(group_role: :hidden)

      described_class.perform_now(contact, force: true, channel: owner_channel)

      expect(Contacts::SyncGroupService).not_to have_received(:new)
    end

    it 'syncs nothing for a blocked group' do
      contact.update!(blocked: true)

      described_class.perform_now(contact, force: true)

      expect(Contacts::SyncGroupService).not_to have_received(:new)
    end

    it 'rescues ProviderUnavailableError without re-raising' do
      allow(Contacts::SyncGroupService).to receive(:new).and_raise(
        Whatsapp::Providers::WhatsappBaileysService::ProviderUnavailableError, 'Provider offline'
      )

      expect { described_class.perform_now(contact) }.not_to raise_error
    end
  end
end

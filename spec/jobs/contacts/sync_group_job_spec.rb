require 'rails_helper'

RSpec.describe Contacts::SyncGroupJob do
  let(:account) { create(:account) }
  let(:channel_x) { create(:channel_whatsapp, account: account, provider: 'native', validate_provider_config: false, sync_templates: false) }
  let(:channel_y) { create(:channel_whatsapp, account: account, provider: 'native', validate_provider_config: false, sync_templates: false) }

  let(:contact) do
    create(:contact, account: account, group_type: :group, identifier: '12345@g.us', additional_attributes: {})
  end
  # The group is on in X and off in Y, whose number is in it too. It is kept, so it has its row in
  # the account's system inbox.
  let!(:row_x) { create(:contact_inbox, contact: contact, inbox: channel_x.inbox, source_id: '12345', group_enabled: true) }
  let!(:row_y) { create(:contact_inbox, contact: contact, inbox: channel_y.inbox, source_id: '12345', group_enabled: false) }
  let(:service) { instance_double(Contacts::SyncGroupService, perform: contact) }

  # A session inbox takes part in a group only while its provider takes part in groups.
  before do
    allow(Contacts::SyncGroupService).to receive(:new).and_return(service)
    allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])
    Whatsapp::Groups::SystemInbox.row_for!(contact)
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

      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: false, channel: channel_x)
    end

    it 'calls SyncGroupService when group_last_synced_at is older than 15 minutes' do
      contact.update!(additional_attributes: { 'group_last_synced_at' => 20.minutes.ago.to_i })

      described_class.perform_now(contact)

      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: false, channel: channel_x)
    end

    it 'skips SyncGroupService when group_last_synced_at is within the last 15 minutes' do
      contact.update!(additional_attributes: { 'group_last_synced_at' => 5.minutes.ago.to_i })

      described_class.perform_now(contact)

      expect(Contacts::SyncGroupService).not_to have_received(:new)
    end

    it 'calls SyncGroupService when recently synced but force is true' do
      contact.update!(additional_attributes: { 'group_last_synced_at' => 5.minutes.ago.to_i })

      described_class.perform_now(contact, force: true)

      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: false, channel: channel_x)
    end

    # An automatic sync runs through a number the group is on in, whichever member inbox saw the
    # event that asked for it (Whatsapp::Groups::Admission.sync_row).
    it 'syncs through an inbox the group is on in whichever inbox asked' do
      described_class.perform_now(contact, soft: true, channel: channel_y, reroute: true)

      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: true, channel: channel_x)
    end

    # Including one queued before `reroute` existed, which named the inbox a person asked through.
    it 'runs a request that names a channel through that channel, the group on there or not' do
      described_class.perform_now(contact, force: true, channel: channel_y)
      expect(Contacts::SyncGroupService).to have_received(:new).with(contact: contact, soft: false, channel: channel_y)
    end

    it 'runs nothing through a named channel whose number left the group' do
      row_y.mark_group_left!

      described_class.perform_now(contact, force: true, channel: channel_y)

      expect(Contacts::SyncGroupService).not_to have_received(:new)
    end

    it 'syncs nothing for a group that is off everywhere' do
      row_x.update!(group_enabled: false)

      described_class.perform_now(contact, force: true, channel: channel_x)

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

require 'rails_helper'

RSpec.describe Contacts::SyncGroupService do
  describe '#perform' do
    it 'raises BadRequest when contact is not a group' do
      contact = create(:contact, group_type: :individual, identifier: ['group', 'g.us'].join('@'))

      expect { described_class.new(contact: contact).perform }.to raise_error(ActionController::BadRequest)
    end

    it 'raises BadRequest when contact has no identifier' do
      contact = create(:contact, group_type: :group, identifier: nil)

      expect { described_class.new(contact: contact).perform }.to raise_error(ActionController::BadRequest)
    end

    it 'raises BadRequest when no channel supports sync_group' do
      contact = create(:contact, group_type: :group, identifier: ['group', 'g.us'].join('@'))

      expect { described_class.new(contact: contact).perform }.to raise_error(ActionController::BadRequest)
    end

    # The caller that supplied a channel means "sync this group as that inbox sees it".
    # Taking the contact's first contact_inbox drove the supplied channel with a
    # conversation belonging to another inbox, writing the result into the wrong one.
    it 'takes the conversation from the supplied channel inbox, not the first one' do
      account = create(:account)
      first = create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false)
      second = create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false)
      contact = create(:contact, account: account, group_type: :group, identifier: ['group', 'g.us'].join('@'))
      create(:contact_inbox, contact: contact, inbox: first.inbox)
      wanted = create(:contact_inbox, contact: contact, inbox: second.inbox, group_enabled: true)
      Whatsapp::Groups::SystemInbox.row_for!(contact)

      allow(second).to receive(:sync_group).and_return(true)

      described_class.new(contact: contact, channel: second).perform

      expect(second).to have_received(:sync_group) do |conversation, **|
        expect(conversation.contact_inbox_id).to eq(wanted.id)
      end
    end

    # A group is synced only while it is kept, through a number still in it
    # (Whatsapp::Groups::Admission.sync_row), the group on in that inbox or not.
    it 'refuses a group that is off everywhere, and a sync through a number that left the group' do
      account = create(:account)
      channel_x = create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false)
      channel_y = create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false)
      contact = create(:contact, account: account, group_type: :group, identifier: ['group', 'g.us'].join('@'))
      row_x = create(:contact_inbox, contact: contact, inbox: channel_x.inbox)
      row_y = create(:contact_inbox, contact: contact, inbox: channel_y.inbox)
      Whatsapp::Groups::SystemInbox.row_for!(contact)
      allow(channel_y).to receive(:sync_group).and_return(true)

      expect { described_class.new(contact: contact, channel: channel_x).perform }.to raise_error(ActionController::BadRequest)

      row_x.update!(group_enabled: true)
      described_class.new(contact: contact, channel: channel_y).perform
      expect(channel_y).to have_received(:sync_group).once

      row_y.mark_group_left!
      expect { described_class.new(contact: contact, channel: channel_y).perform }.to raise_error(ActionController::BadRequest)
      expect(Conversation.where(contact: contact)).to be_empty
    end

    # The providers read only the contact, the inbox and the membership, and take the group's
    # lock around their own writes: nothing here waits on a busy chat or reads its threads.
    it "hands the provider the syncing number's membership without taking the group's lock" do
      channel = create(:channel_whatsapp, provider: 'baileys', validate_provider_config: false)
      contact = create(:contact, account: channel.account, group_type: :group, identifier: ['group', 'g.us'].join('@'))
      contact_inbox = create(:contact_inbox, contact: contact, inbox: channel.inbox, group_enabled: true)
      Whatsapp::Groups::SystemInbox.row_for!(contact)
      allow(channel).to receive(:sync_group).and_return(true)
      allow(contact).to receive(:group_channel).and_return(channel)
      allow(Whatsapp::Groups::SystemInbox).to receive(:under_group_lock).and_call_original

      described_class.new(contact: contact).perform

      expect(Whatsapp::Groups::SystemInbox).not_to have_received(:under_group_lock)
      expect(channel).to have_received(:sync_group) do |conversation, soft:|
        expect(conversation).to have_attributes(contact_inbox_id: contact_inbox.id, persisted?: false)
        expect(soft).to be(false)
      end
    end

    # The group's next message opens its conversation: the sync files the roster only.
    it 'opens no conversation for a group that has none' do
      channel = create(:channel_whatsapp, provider: 'baileys', validate_provider_config: false)
      contact = create(:contact, account: channel.account, group_type: :group, identifier: ['group', 'g.us'].join('@'))
      contact_inbox = create(:contact_inbox, contact: contact, inbox: channel.inbox, group_enabled: true)
      Whatsapp::Groups::SystemInbox.row_for!(contact)
      allow(channel).to receive(:sync_group).and_return(true)

      described_class.new(contact: contact, channel: channel).perform

      expect(channel).to have_received(:sync_group) do |conversation, **|
        expect(conversation).to have_attributes(contact_inbox_id: contact_inbox.id, inbox_id: channel.inbox.id, persisted?: false)
      end
      expect(Conversation.where(contact: contact)).to be_empty
    end

    it 'announces nothing when the provider skipped the sync' do
      channel = create(:channel_whatsapp, provider: 'baileys', validate_provider_config: false)
      contact = create(:contact, account: channel.account, group_type: :group, identifier: ['group', 'g.us'].join('@'))
      create(:contact_inbox, contact: contact, inbox: channel.inbox, group_enabled: true)
      Whatsapp::Groups::SystemInbox.row_for!(contact)
      allow(channel).to receive(:sync_group).and_return(false)
      allow(Rails.configuration.dispatcher).to receive(:dispatch)

      described_class.new(contact: contact, channel: channel).perform

      expect(Rails.configuration.dispatcher).not_to have_received(:dispatch).with(Events::Types::CONTACT_GROUP_SYNCED, any_args)
    end

    it 'dispatches contact_group_synced event' do
      channel = create(:channel_whatsapp, provider: 'baileys', validate_provider_config: false)
      contact = create(:contact, account: channel.account, group_type: :group, identifier: ['group', 'g.us'].join('@'))
      create(:contact_inbox, contact: contact, inbox: channel.inbox, group_enabled: true)
      Whatsapp::Groups::SystemInbox.row_for!(contact)

      allow(channel).to receive(:sync_group).and_return(true)
      allow(contact).to receive(:group_channel).and_return(channel)

      expect(Rails.configuration.dispatcher).to receive(:dispatch)
        .with(Events::Types::CONTACT_GROUP_SYNCED, anything, contact: contact, channel: channel)

      described_class.new(contact: contact).perform
    end

    # Answering `sync_group` is not the same as being able to carry it out: an inbox on
    # the session layer that takes group conversations and answers no group commands
    # returns without syncing, and this endpoint would otherwise report success over a
    # roster nobody read.
    it 'refuses a session inbox that cannot manage groups' do
      channel = create(:channel_whatsapp, provider: 'native', validate_provider_config: false, sync_templates: false)
      contact = create(:contact, account: channel.account, group_type: :group, identifier: ['group', 'g.us'].join('@'))
      create(:contact_inbox, contact: contact, inbox: channel.inbox, group_enabled: true)
      allow(Whatsapp::Session::Registry).to receive(:capabilities_for).and_return(%w[groups])

      expect { described_class.new(contact: contact, channel: channel).perform }
        .to raise_error(ActionController::BadRequest)
    end

    # And the guard reaches only the providers the split applies to. A legacy provider's
    # own service decides whether it can sync, and asking the descriptor for one would
    # newly refuse this endpoint whenever the installation-wide switch is off.
    it 'leaves a legacy provider to its own service' do
      channel = create(:channel_whatsapp, provider: 'baileys', validate_provider_config: false)
      contact = create(:contact, account: channel.account, group_type: :group, identifier: ['group', 'g.us'].join('@'))
      create(:contact_inbox, contact: contact, inbox: channel.inbox, group_enabled: true)
      Whatsapp::Groups::SystemInbox.row_for!(contact)
      allow(channel).to receive(:sync_group).and_return(true)

      described_class.new(contact: contact, channel: channel).perform

      expect(channel).to have_received(:sync_group)
    end
  end
end

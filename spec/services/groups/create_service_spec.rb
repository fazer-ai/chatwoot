require 'rails_helper'

RSpec.describe Groups::CreateService do
  let(:account) { create(:account) }
  let(:inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:jid) { ['120363000000000077', 'g.us'].join('@') }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    allow(inbox.channel).to receive(:create_group).and_return({ id: jid })
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
  end

  # Unlike a group the number is added to, which stays off until an admin turns it on, a group the
  # agent creates is on in the inbox it was created from, and its conversation opens in the system inbox.
  it 'turns on the group it created in the inbox it was created from, and opens its conversation in the system inbox' do
    expect(described_class.new(inbox: inbox, subject: 'Projeto', participants: ['+5541999990000']).perform).to eq(group_jid: jid)

    row = inbox.contact_inboxes.joins(:contact).find_by(contacts: { identifier: jid })
    expect(row).to be_group_enabled
    expect(row.contact.name).to eq('Projeto')
    expect(Contacts::SyncGroupJob).to have_received(:perform_later).with(row.contact, channel: inbox.channel, reroute: true)
    expect(row.conversations).to be_empty
    conversation = Conversation.find_by!(contact: row.contact)
    expect(conversation.inbox).to eq(Whatsapp::Groups::SystemInbox.find(account))
  end

  # A join event handled at the same moment holds the group's lock, and so does turning it off: the
  # conversation is opened under it, and only while the group is still kept.
  it 'opens no conversation for a group turned off while it waited for the lock' do
    allow(Whatsapp::Groups::SystemInbox).to receive(:under_group_lock).and_wrap_original do |original, contact, **kwargs, &block|
      ContactInbox.where(contact: contact).where.not(inbox_id: Whatsapp::Groups::SystemInbox.find(account)&.id)
                  .update_all(group_enabled: false) # rubocop:disable Rails/SkipsModelValidations
      original.call(contact, **kwargs, &block)
    end

    described_class.new(inbox: inbox, subject: 'Projeto', participants: []).perform

    expect(Conversation.count).to eq(0)
  end

  it 'takes the row the join event already recorded' do
    contact = create(:contact, account: account, identifier: jid, group_type: :group)
    existing = create(:contact_inbox, contact: contact, inbox: inbox, source_id: '120363000000000077')

    described_class.new(inbox: inbox, subject: 'Projeto', participants: []).perform

    expect(existing.reload).to be_group_enabled
    expect(ContactInbox.where(contact: contact).where.not(inbox_id: Whatsapp::Groups::SystemInbox.find(account).id).count).to eq(1)
  end
end

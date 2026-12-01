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

  # Unlike a group the number is added to, which stays hidden until an admin picks its
  # inbox, a group the agent creates is shown where it was created, so its conversation opens.
  it 'shows the group it created in the inbox it was created from' do
    expect(described_class.new(inbox: inbox, subject: 'Projeto', participants: ['+5541999990000']).perform).to eq(group_jid: jid)

    row = inbox.contact_inboxes.joins(:contact).find_by(contacts: { identifier: jid })
    expect(row).to be_group_owner
    expect(row.contact.name).to eq('Projeto')
    expect(Contacts::SyncGroupJob).to have_received(:perform_later).with(row.contact, channel: inbox.channel, reroute: true)
    # The agent asked for this group, and the dashboard opens its conversation.
    expect(row.conversations.count).to eq(1)
  end

  # A join event handled at the same moment holds the owner's chat lock, and so does a hide:
  # the thread is opened under it, and only while the group is still shown here.
  it 'opens no thread for a group hidden while it waited for the chat lock' do
    allow(Whatsapp::Groups::Admission).to receive(:with_owner_lock).and_wrap_original do |original, owner, contact, **kwargs, &block|
      owner.update!(group_role: :hidden)
      original.call(owner, contact, **kwargs, &block)
    end

    described_class.new(inbox: inbox, subject: 'Projeto', participants: []).perform

    expect(Conversation.where(inbox: inbox)).to be_empty
  end

  it 'takes the row the join event already recorded' do
    contact = create(:contact, account: account, identifier: jid, group_type: :group)
    existing = create(:contact_inbox, contact: contact, inbox: inbox, source_id: '120363000000000077')

    described_class.new(inbox: inbox, subject: 'Projeto', participants: []).perform

    expect(existing.reload).to be_group_owner
    expect(ContactInbox.where(contact: contact).count).to eq(1)
  end
end

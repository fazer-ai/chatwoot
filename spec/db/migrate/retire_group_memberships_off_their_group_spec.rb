require 'rails_helper'
require Rails.root.join('db/migrate/20261201203000_retire_group_memberships_off_their_group')

RSpec.describe RetireGroupMembershipsOffTheirGroup do
  let(:account) { create(:account) }
  let(:inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:other_inbox) do
    create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox
  end
  let(:group) { create(:contact, account: account, identifier: ['120363000000000094', 'g.us'].join('@'), group_type: :group) }

  it "retires a group membership written under another id than its group's, and keeps the rest" do
    matching = create(:contact_inbox, contact: group, inbox: inbox, source_id: '120363000000000094', group_role: :owner)
    off = create(:contact_inbox, contact: group, inbox: other_inbox, source_id: '120363000000000093')
    person = create(:contact, account: account, identifier: 'someone')
    individual = create(:contact_inbox, contact: person, inbox: inbox, source_id: '5511977776666')

    ActiveRecord::Migration.suppress_messages { described_class.new.up }

    expect(off.reload.group_left_at).to be_present
    expect(matching.reload.group_left_at).to be_nil
    expect(individual.reload.group_left_at).to be_nil
  end
end

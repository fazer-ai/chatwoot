require 'rails_helper'
require Rails.root.join('db/migrate/20261211120000_retire_whatsapp_groups_system_inbox.rb')

# Checkpoint 4 (#1138): the inbox condition aliases go with the system inbox, written as the
# operators the release before already read them as, and the unread counts cached while groups were
# counted under every inbox they were on in are dropped. Nothing else changes, so the rollback of
# checkpoint 3 still finds its data.
RSpec.describe RetireWhatsappGroupsSystemInbox do
  let(:account) { create(:account) }
  let(:inbox) { create(:inbox, account: account) }

  def migrate(direction) = ActiveRecord::Migration.suppress_messages { described_class.new.migrate(direction) }

  def rule_with(conditions)
    rule = create(:automation_rule, account: account, event_name: 'message_created',
                                    conditions: [{ attribute_key: 'status', filter_operator: 'equal_to', values: ['open'], query_operator: nil }],
                                    actions: [{ action_name: 'add_label', action_params: ['grupo'] }])
    rule.update_columns(conditions: conditions, updated_at: 2.days.ago) # rubocop:disable Rails/SkipsModelValidations
    rule
  end

  describe 'up' do
    it 'writes an inbox condition stored with an alias as its operator, in order, leaving the rest and updated_at alone' do
      conditions = [
        { 'attribute_key' => 'inbox_id', 'filter_operator' => 'contains', 'values' => [inbox.id], 'query_operator' => 'and' },
        { 'attribute_key' => 'status', 'filter_operator' => 'contains', 'values' => ['open'], 'query_operator' => 'or' },
        { 'attribute_key' => 'inbox_id', 'filter_operator' => 'does_not_contain', 'values' => [inbox.id], 'query_operator' => 'and' },
        { 'attribute_key' => 'inbox_id', 'filter_operator' => 'contains', 'values' => ['x'], 'custom_attribute_type' => 'contact_attribute',
          'query_operator' => nil }
      ]
      rule = rule_with(conditions)
      updated_at = rule.reload.updated_at
      untouched = rule_with([{ 'attribute_key' => 'inbox_id', 'filter_operator' => 'equal_to', 'values' => [inbox.id], 'query_operator' => nil }])

      migrate(:up)

      expect(rule.reload.conditions.pluck('filter_operator')).to eq(%w[equal_to contains not_equal_to contains])
      expect(rule.conditions.map { |condition| condition.except('filter_operator') }).to eq(conditions.map { |c| c.except('filter_operator') })
      expect(rule.updated_at).to eq(updated_at)
      expect(untouched.reload.conditions.first['filter_operator']).to eq('equal_to')
    end

    # The rollback of checkpoint 3 puts a rule back only while it reads exactly what the move left.
    it 'writes the same operators in what the move of checkpoint 3 recorded it left, keeping what the rule was' do
      before = [{ 'attribute_key' => 'inbox_id', 'filter_operator' => 'contains', 'values' => [inbox.id, 999], 'query_operator' => nil }]
      left = [{ 'attribute_key' => 'inbox_id', 'filter_operator' => 'contains', 'values' => [inbox.id], 'query_operator' => nil }]
      rule = rule_with(left)
      InstallationConfig.create!(name: Whatsapp::Groups::ReplicaMigration::Rules::BACKUP,
                                 value: { rule.id.to_s => { 'conditions' => before, 'active' => true,
                                                            'migrated' => { 'conditions' => left, 'active' => false } } })

      migrate(:up)
      saved = InstallationConfig.find_by!(name: Whatsapp::Groups::ReplicaMigration::Rules::BACKUP).value[rule.id.to_s]

      expect(saved['conditions']).to eq(before)
      expect(saved['migrated']['conditions']).to eq(rule.reload.conditions)
      expect(saved['migrated']['conditions'].first['filter_operator']).to eq('equal_to')
    end

    it 'drops the cached unread counts of an account with a system inbox only' do
      Whatsapp::Groups::SystemInbox.for!(account)
      other = create(:account)
      allow(Conversations::UnreadCounts::Store).to receive(:clear_account!)

      migrate(:up)

      expect(Conversations::UnreadCounts::Store).to have_received(:clear_account!).with(account.id).once
      expect(Conversations::UnreadCounts::Store).not_to have_received(:clear_account!).with(other.id)
    end
  end

  describe 'down' do
    it 'writes no condition back and drops the cached counts again' do
      Whatsapp::Groups::SystemInbox.for!(account)
      rule = rule_with([{ 'attribute_key' => 'inbox_id', 'filter_operator' => 'contains', 'values' => [inbox.id], 'query_operator' => nil }])
      migrate(:up)
      allow(Conversations::UnreadCounts::Store).to receive(:clear_account!)

      migrate(:down)

      expect(rule.reload.conditions.first['filter_operator']).to eq('equal_to')
      expect(Conversations::UnreadCounts::Store).to have_received(:clear_account!).with(account.id)
    end
  end
end

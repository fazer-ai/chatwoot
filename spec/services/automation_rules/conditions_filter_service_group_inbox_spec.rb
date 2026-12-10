require 'rails_helper'

# A WhatsApp group's conversation is kept in the account's system inbox, which no rule can name. The
# Inbox condition asks about the inboxes the conversation is seen through instead: the real ones
# the group is on in (GroupAudience), for every operator the condition takes (#1087).
describe AutomationRules::ConditionsFilterService do
  include_context 'with a WhatsApp group in two Baileys inboxes'

  let(:inbox_z) { groups_baileys_channel('+5511900000003', 'https://z.baileys.test').inbox }

  before do
    group_on_in(inbox_x, inbox_y, seen_by: [inbox_x, inbox_y, inbox_z])
  end

  def rule(operator, inboxes, event: 'message_created')
    build(:automation_rule, account: account, event_name: event, actions: [{ action_name: 'add_label', action_params: ['t'] }],
                            conditions: [{ attribute_key: 'inbox_id', filter_operator: operator, values: inboxes.map(&:id), query_operator: nil }])
  end

  def matches?(automation_rule, conversation = group_conversation)
    described_class.new(automation_rule, conversation, { message: conversation.messages.last }).perform
  end

  describe 'a group conversation' do
    it 'is in an inbox the group is on in, and not in one it is off in or the system inbox' do
      expect(matches?(rule('equal_to', [inbox_x]))).to be(true)
      expect(matches?(rule('equal_to', [inbox_y]))).to be(true)
      expect(matches?(rule('equal_to', [inbox_z]))).to be(false)
      expect(matches?(rule('equal_to', [system_inbox]))).to be(false)

      expect(matches?(rule('not_equal_to', [inbox_x]))).to be(false)
      expect(matches?(rule('not_equal_to', [inbox_z]))).to be(true)
      expect(matches?(rule('not_equal_to', [system_inbox]))).to be(true)
    end

    it 'answers contains and does_not_contain as membership in the list' do
      expect(matches?(rule('contains', [inbox_x, inbox_z]))).to be(true)
      expect(matches?(rule('contains', [inbox_z, system_inbox]))).to be(false)
      expect(matches?(rule('does_not_contain', [inbox_z, system_inbox]))).to be(true)
      expect(matches?(rule('does_not_contain', [inbox_y, inbox_z]))).to be(false)
    end

    it 'follows the group turned off and on again, with nothing cached' do
      group_off_in(inbox_x)
      expect(matches?(rule('equal_to', [inbox_x]))).to be(false)

      Whatsapp::Groups::Enable.new(contact_inbox: row_in(inbox_x)).perform
      expect(matches?(rule('equal_to', [inbox_x]))).to be(true)
    end

    it 'leaves out an inbox whose number left the group' do
      row_in(inbox_y).mark_group_left!

      expect(matches?(rule('equal_to', [inbox_y]))).to be(false)
      expect(matches?(rule('equal_to', [inbox_x]))).to be(true)
    end

    it 'is valid with contains, saved as equal_to, the operator the editor shows' do
      expect(AutomationRules::ConditionValidationService.new(rule('contains', [inbox_x])).perform).to be(true)

      saved = rule('does_not_contain', [inbox_x]).tap(&:save!).reload
      expect(saved.conditions.first['filter_operator']).to eq('not_equal_to')
      expect(rule('contains', [inbox_x]).tap(&:save!).reload.conditions.first['filter_operator']).to eq('equal_to')
    end

    it 'has an inbox while the group is on somewhere, and none once it is off everywhere' do
      expect(matches?(rule('is_present', []))).to be(true)
      expect(matches?(rule('is_not_present', []))).to be(false)

      group_off_in(inbox_x)
      group_off_in(inbox_y)
      expect(matches?(rule('is_present', []))).to be(false)
      expect(matches?(rule('is_not_present', []))).to be(true)
    end

    it 'meets nothing with an empty list or one that holds something other than an id' do
      expect(matches?(rule('not_equal_to', []))).to be(false)
      bad = rule('not_equal_to', [inbox_z])
      bad.conditions.first['values'] = [inbox_z.id, 'abc']
      expect(matches?(bad)).to be(false)
    end

    it 'reads the group membership once for every inbox clause of one evaluation' do
      both = rule('equal_to', [inbox_x])
      both.conditions = [
        { 'attribute_key' => 'inbox_id', 'filter_operator' => 'equal_to', 'values' => [inbox_z.id], 'query_operator' => 'OR' },
        { 'attribute_key' => 'inbox_id', 'filter_operator' => 'not_equal_to', 'values' => [inbox_z.id], 'query_operator' => nil }
      ]
      allow(GroupAudience).to receive(:visible_rows).and_call_original

      expect(matches?(both)).to be(true)
      expect(GroupAudience).to have_received(:visible_rows).once
    end

    it 'keeps the armed waits of a rule whose stored alias is only rewritten on save' do
      legacy = rule('equal_to', [inbox_x], event: 'conversation_updated').tap(&:save!)
      legacy.update_column(:conditions, [legacy.conditions.first.merge('filter_operator' => 'contains')]) # rubocop:disable Rails/SkipsModelValidations
      legacy.reload.update!(execution_delay: 30)
      create(:automation_rule_pending_execution, account: account, automation_rule: legacy, conversation: group_conversation)
      legacy.update_column(:conditions, [legacy.conditions.first.merge('filter_operator' => 'contains')]) # rubocop:disable Rails/SkipsModelValidations

      legacy.reload.update!(name: 'renomeada')

      expect(legacy.reload.conditions.first['filter_operator']).to eq('equal_to')
      expect(legacy.pending_executions.armed.count).to eq(1)
    end

    it 'never counts the system inbox, with groups switched off too' do
      conversation = group_conversation
      with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
        expect(matches?(rule('equal_to', [system_inbox]), conversation)).to be(false)
        expect(matches?(rule('not_equal_to', [system_inbox]), conversation)).to be(true)
      end
    end
  end

  describe 'an ordinary conversation' do
    let(:contact) { create(:contact, account: account) }
    let(:conversation) { create(:conversation, account: account, inbox: inbox_y, contact: contact) }

    before { create(:message, conversation: conversation, account: account, inbox: inbox_y, message_type: :incoming) }

    it 'keeps asking about its own inbox' do
      expect(matches?(rule('equal_to', [inbox_y]), conversation)).to be(true)
      expect(matches?(rule('equal_to', [inbox_x]), conversation)).to be(false)
      expect(matches?(rule('not_equal_to', [inbox_x]), conversation)).to be(true)
      expect(matches?(rule('contains', [inbox_y, inbox_z]), conversation)).to be(true)
      expect(matches?(rule('does_not_contain', [inbox_x, inbox_z]), conversation)).to be(true)
      expect(matches?(rule('does_not_contain', [inbox_y]), conversation)).to be(false)
    end

    it 'fires a rule of inbox X OR inbox Y in a conversation of inbox Y' do
      either = build(:automation_rule, account: account, event_name: 'message_created', actions: [{ action_name: 'add_label', action_params: ['t'] }],
                                       conditions: [
                                         { attribute_key: 'inbox_id', filter_operator: 'equal_to', values: [inbox_x.id], query_operator: 'OR' },
                                         { attribute_key: 'inbox_id', filter_operator: 'equal_to', values: [inbox_y.id], query_operator: nil }
                                       ])

      expect(matches?(either, conversation)).to be(true)
    end
  end
end

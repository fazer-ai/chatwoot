require 'rails_helper'

# An automation tells a WhatsApp group's conversation from an individual one by `group_type` (#1049),
# with the values and operators of the conversation filter. With groups turned off, every
# conversation counts as individual.
RSpec.describe 'Automation group_type condition' do # rubocop:disable RSpec/DescribeClass
  let(:account) { create(:account) }
  let(:individual) { create(:conversation, account: account) }
  let(:group) { create(:conversation, account: account, group_type: :group) }
  let(:groups_enabled) { 'true' }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: groups_enabled) { example.run } }

  def rule_with(operator, values, event: 'conversation_updated')
    condition = { 'attribute_key' => 'group_type', 'filter_operator' => operator, 'values' => values, 'query_operator' => nil }
    create(:automation_rule, account: account, event_name: event, conditions: [condition])
  end

  def matches?(rule, conversation, message: nil)
    AutomationRules::ConditionsFilterService.new(rule, conversation, { changed_attributes: {}, message: message }).perform
  end

  it 'is accepted as an automation condition' do
    expect(rule_with('equal_to', ['individual'])).to be_valid
  end

  it 'refuses a value the condition does not know' do
    rule = build(:automation_rule, account: account, event_name: 'conversation_created',
                                   conditions: [{ 'attribute_key' => 'group_type', 'filter_operator' => 'equal_to', 'values' => ['unsupported'],
                                                  'query_operator' => nil }])

    expect(rule).not_to be_valid
    expect(rule.errors[:conditions]).to be_present
  end

  it 'refuses the condition with no value' do
    rule = build(:automation_rule, account: account, event_name: 'conversation_created',
                                   conditions: [{ 'attribute_key' => 'group_type', 'filter_operator' => 'equal_to', 'values' => [],
                                                  'query_operator' => nil }])

    expect(rule).not_to be_valid
  end

  it 'refuses an operator the condition does not take' do
    rule = build(:automation_rule, account: account, event_name: 'conversation_created',
                                   conditions: [{ 'attribute_key' => 'group_type', 'filter_operator' => 'contains', 'values' => ['group'],
                                                  'query_operator' => nil }])

    expect(rule).not_to be_valid
  end

  it 'refuses values that are not a list' do
    rule = build(:automation_rule, account: account, event_name: 'conversation_created',
                                   conditions: [{ 'attribute_key' => 'group_type', 'filter_operator' => 'equal_to', 'values' => 'group',
                                                  'query_operator' => nil }])

    expect(rule).not_to be_valid
  end

  it 'refuses the condition on a trigger outside the five it is offered on' do
    %w[message_edited monitor_matched].each do |event|
      rule = build(:automation_rule, account: account, event_name: event,
                                     conditions: [{ 'attribute_key' => 'group_type', 'filter_operator' => 'equal_to', 'values' => ['group'],
                                                    'query_operator' => nil }])

      expect(rule).not_to be_valid, event
    end
  end

  it 'reserves the key for new account attributes' do
    %w[conversation_attribute contact_attribute].each do |model|
      definition = build(:custom_attribute_definition, account: account, attribute_key: 'group_type', attribute_model: model,
                                                       attribute_display_type: 'text')

      expect(definition).not_to be_valid, model
    end
  end

  it 'refuses the built-in condition in an account whose attribute already took the key' do
    definition = build(:custom_attribute_definition, account: account, attribute_key: 'group_type', attribute_model: 'conversation_attribute',
                                                     attribute_display_type: 'text')
    definition.save!(validate: false)

    expect(build(:automation_rule, account: account, event_name: 'conversation_updated',
                                   conditions: [{ 'attribute_key' => 'group_type', 'filter_operator' => 'equal_to', 'values' => ['group'],
                                                  'query_operator' => nil }])).not_to be_valid
  end

  it 'refuses a condition on an account attribute named group_type the account does not have' do
    rule = build(:automation_rule, account: account, event_name: 'conversation_created',
                                   conditions: [{ 'attribute_key' => 'group_type', 'filter_operator' => 'equal_to', 'values' => ['vip'],
                                                  'custom_attribute_type' => 'conversation_attribute', 'query_operator' => nil }])

    expect(rule).not_to be_valid
  end

  # An account attribute that happens to be called group_type keeps its own values.
  it 'leaves alone a condition on an account attribute named group_type' do
    build(:custom_attribute_definition, account: account, attribute_key: 'group_type', attribute_model: 'conversation_attribute',
                                        attribute_display_type: 'text').save!(validate: false)
    rule = build(:automation_rule, account: account, event_name: 'conversation_created',
                                   conditions: [{ 'attribute_key' => 'group_type', 'filter_operator' => 'equal_to', 'values' => ['vip'],
                                                  'custom_attribute_type' => 'conversation_attribute', 'query_operator' => nil }])

    expect(rule).to be_valid
  end

  it 'matches either type when the condition lists both' do
    rule = rule_with('equal_to', %w[individual group])

    expect(matches?(rule, individual)).to be(true)
    expect(matches?(rule, group)).to be(true)
  end

  it 'matches individual conversations with equal_to individual' do
    rule = rule_with('equal_to', ['individual'])

    expect(matches?(rule, individual)).to be(true)
    expect(matches?(rule, group)).to be(false)
  end

  it 'matches group conversations with equal_to group' do
    rule = rule_with('equal_to', ['group'])

    expect(matches?(rule, group)).to be(true)
    expect(matches?(rule, individual)).to be(false)
  end

  it 'inverts with not_equal_to' do
    expect(matches?(rule_with('not_equal_to', ['group']), individual)).to be(true)
    expect(matches?(rule_with('not_equal_to', ['group']), group)).to be(false)
    expect(matches?(rule_with('not_equal_to', ['individual']), group)).to be(true)
  end

  it 'reads the conversation of a message on message_created' do
    rule = rule_with('equal_to', ['group'], event: 'message_created')
    message = create(:message, account: account, conversation: group, inbox: group.inbox, message_type: :incoming)

    expect(matches?(rule, group, message: message)).to be(true)
  end

  context 'with groups turned off' do
    let(:groups_enabled) { 'false' }

    it 'keeps a saved rule valid' do
      expect(rule_with('equal_to', ['group'])).to be_valid
    end

    it 'combines with the other conditions of the rule' do
      condition = { 'attribute_key' => 'group_type', 'filter_operator' => 'equal_to', 'values' => ['group'], 'query_operator' => 'OR' }
      status = { 'attribute_key' => 'status', 'filter_operator' => 'equal_to', 'values' => ['open'], 'query_operator' => nil }
      rule = create(:automation_rule, account: account, event_name: 'conversation_updated', conditions: [condition, status])

      expect(matches?(rule, group)).to be(true)
    end

    it 'counts every conversation as individual' do
      expect(matches?(rule_with('equal_to', ['individual']), group)).to be(true)
      expect(matches?(rule_with('equal_to', ['group']), group)).to be(false)
      expect(matches?(rule_with('not_equal_to', ['individual']), group)).to be(false)
      expect(matches?(rule_with('not_equal_to', ['group']), individual)).to be(true)
    end
  end
end

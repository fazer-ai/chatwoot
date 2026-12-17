require 'rails_helper'
require Rails.root.join 'spec/models/concerns/reauthorizable_shared.rb'

RSpec.describe AutomationRule do
  describe 'concerns' do
    it_behaves_like 'reauthorizable'
  end

  describe 'associations' do
    let(:account) { create(:account) }
    let(:params) do
      {
        name: 'Notify Conversation Created and mark priority query',
        description: 'Notify all administrator about conversation created and mark priority query',
        event_name: 'conversation_created',
        account_id: account.id,
        conditions: [
          {
            attribute_key: 'browser_language',
            filter_operator: 'equal_to',
            values: ['en'],
            query_operator: 'AND'
          },
          {
            attribute_key: 'country_code',
            filter_operator: 'equal_to',
            values: %w[USA UK],
            query_operator: nil
          }
        ],
        actions: [
          {
            action_name: :send_message,
            action_params: ['Welcome to the chatwoot platform.']
          },
          {
            action_name: :assign_team,
            action_params: [1]
          },
          {
            action_name: :remove_assigned_agent
          },
          {
            action_name: :remove_assigned_team
          },
          {
            action_name: :add_label,
            action_params: %w[support priority_customer]
          },
          {
            action_name: :assign_agent,
            action_params: [1]
          }
        ]
      }.with_indifferent_access
    end

    it 'returns valid record' do
      rule = FactoryBot.build(:automation_rule, params)
      expect(rule.valid?).to be true
    end

    it 'returns invalid record' do
      params[:conditions][0].delete('query_operator')
      rule = FactoryBot.build(:automation_rule, params)
      expect(rule.valid?).to be false
      expect(rule.errors.messages[:conditions]).to eq(['Automation conditions should have query operator.'])
    end

    it 'allows labels as a valid condition attribute' do
      params[:conditions] = [
        {
          attribute_key: 'labels',
          filter_operator: 'equal_to',
          values: ['bug'],
          query_operator: nil
        }
      ]
      rule = FactoryBot.build(:automation_rule, params)
      expect(rule.valid?).to be true
    end

    it 'validates label condition operators' do
      params[:conditions] = [
        {
          attribute_key: 'labels',
          filter_operator: 'is_present',
          values: [],
          query_operator: nil
        }
      ]
      rule = FactoryBot.build(:automation_rule, params)
      expect(rule.valid?).to be true
    end

    it 'allows private_note as a valid condition attribute' do
      params[:conditions] = [
        {
          attribute_key: 'private_note',
          filter_operator: 'equal_to',
          values: [true],
          query_operator: nil
        }
      ]
      rule = FactoryBot.build(:automation_rule, params)
      expect(rule.valid?).to be true
    end
  end

  describe 'reauthorizable' do
    context 'when prompt_reauthorization!' do
      it 'marks the rule inactive' do
        rule = create(:automation_rule)
        expect(rule.active).to be true
        rule.prompt_reauthorization!
        expect(rule.active).to be false
      end
    end

    context 'when reauthorization_required?' do
      it 'unsets the error count if conditions are updated' do
        rule = create(:automation_rule)
        rule.prompt_reauthorization!
        expect(rule.reauthorization_required?).to be true

        rule.update!(conditions: [{ attribute_key: 'browser_language', filter_operator: 'equal_to', values: ['en'], query_operator: 'AND' }])
        expect(rule.reauthorization_required?).to be false
      end

      it 'will not unset the error count if conditions are not updated' do
        rule = create(:automation_rule)
        rule.prompt_reauthorization!
        expect(rule.reauthorization_required?).to be true

        rule.update!(name: 'Updated name')
        expect(rule.reauthorization_required?).to be true
      end
    end
  end

  describe 'create_scheduled_message action validation' do
    let(:account) { create(:account) }

    def build_rule_with_scheduled_message(action_params)
      FactoryBot.build(:automation_rule,
                       account: account,
                       event_name: 'conversation_created',
                       conditions: [{ attribute_key: 'status', filter_operator: 'equal_to', values: ['open'], query_operator: nil }],
                       actions: [{ action_name: 'create_scheduled_message', action_params: [action_params] }])
    end

    it 'is valid with content and valid delay' do
      rule = build_rule_with_scheduled_message({ 'content' => 'Hello', 'delay_minutes' => 60 })
      expect(rule).to be_valid
    end

    it 'is valid with template_params and valid delay' do
      rule = build_rule_with_scheduled_message({ 'template_params' => { 'name' => 'test' }, 'delay_minutes' => 60 })
      expect(rule).to be_valid
    end

    it 'is invalid when delay_minutes is below minimum' do
      rule = build_rule_with_scheduled_message({ 'content' => 'Hello', 'delay_minutes' => 0 })
      expect(rule).not_to be_valid
      expect(rule.errors[:actions]).to be_present
    end

    it 'is invalid when delay_minutes exceeds maximum' do
      rule = build_rule_with_scheduled_message({ 'content' => 'Hello', 'delay_minutes' => described_class::MAX_SCHEDULED_MESSAGE_DELAY_MINUTES + 1 })
      expect(rule).not_to be_valid
      expect(rule.errors[:actions]).to be_present
    end

    it 'is valid at maximum delay boundary' do
      rule = build_rule_with_scheduled_message({ 'content' => 'Hello', 'delay_minutes' => described_class::MAX_SCHEDULED_MESSAGE_DELAY_MINUTES })
      expect(rule).to be_valid
    end

    it 'is valid at minimum delay boundary' do
      rule = build_rule_with_scheduled_message({ 'content' => 'Hello', 'delay_minutes' => 1 })
      expect(rule).to be_valid
    end

    it 'is invalid without content, attachment, or template_params' do
      rule = build_rule_with_scheduled_message({ 'delay_minutes' => 60 })
      expect(rule).not_to be_valid
      expect(rule.errors[:actions]).to be_present
    end
  end

  describe 'send_interactive_list action validation' do
    let(:account) { create(:account) }
    let(:valid_params) do
      {
        'body' => 'Escolha o atendimento:',
        'button_text' => 'Ver opções',
        'items' => [{ 'title' => 'Falar com vendas', 'description' => 'Planos e preços' }, { 'title' => 'Suporte' }]
      }
    end

    def rule_with_list(action_params)
      build(:automation_rule, account: account, actions: [{ action_name: 'send_interactive_list', action_params: [action_params] }])
    end

    def list_error(key)
      I18n.t("errors.automation.interactive_list.#{key}")
    end

    it 'accepts a list within the WhatsApp limits' do
      params = valid_params.merge('button_text' => 'B' * 20,
                                  'items' => Array.new(10) { |index| { 'title' => format('%024d', index), 'description' => 'D' * 72 } })

      expect(rule_with_list(params)).to be_valid
    end

    {
      'a missing body' => [{ 'body' => ' ' }, 'body_required'],
      'a body over 1024 characters' => [{ 'body' => 'a' * 1025 }, 'body_too_long'],
      'a missing button text' => [{ 'button_text' => '' }, 'button_text_required'],
      'a button text over 20 characters' => [{ 'button_text' => 'b' * 21 }, 'button_text_too_long'],
      'no options' => [{ 'items' => [] }, 'items_count'],
      'more than 10 options' => [{ 'items' => Array.new(11) { |index| { 'title' => "Opção #{index}" } } }, 'items_count'],
      'an option that is not an object' => [{ 'items' => ['Agendar'] }, 'items_invalid'],
      'an option without a title' => [{ 'items' => [{ 'title' => ' ', 'description' => 'x' }] }, 'item_title_required'],
      'an option title over 24 characters' => [{ 'items' => [{ 'title' => 't' * 25 }] }, 'item_title_too_long'],
      'an option description over 72 characters' => [{ 'items' => [{ 'title' => 'Suporte', 'description' => 'd' * 73 }] },
                                                     'item_description_too_long'],
      'a body that is not text' => [{ 'body' => 123 }, 'body_required'],
      'a button text that is not text' => [{ 'button_text' => 12 }, 'button_text_required'],
      'an option title that is not text' => [{ 'items' => [{ 'title' => 1 }] }, 'items_invalid'],
      'an option description that is not text' => [{ 'items' => [{ 'title' => 'Suporte', 'description' => { 'x' => 1 } }] }, 'items_invalid'],
      'two titles that differ only in case' => [{ 'items' => [{ 'title' => 'Suporte' }, { 'title' => 'SUPORTE ' }] }, 'item_titles_not_unique']
    }.each do |label, (overrides, error)|
      it "refuses #{label}" do
        rule = rule_with_list(valid_params.merge(overrides))

        expect(rule).not_to be_valid
        expect(rule.errors[:actions]).to eq([list_error(error)])
      end
    end

    # WhatsApp refuses a list whose button label carries an emoji or Markdown, on every contact the rule
    # reaches, so the label is refused while the admin is still editing it. The body has no such limit.
    {
      'an emoji in the button text' => '📋 Opções',
      'a flag in the button text' => 'Opções 🇧🇷',
      'a keycap in the button text' => '1️⃣ Opções',
      'bold Markdown in the button text' => '*Opções*',
      'italic Markdown in the button text' => '_Opções_',
      'strikethrough Markdown in the button text' => '~Opções~',
      'monospace Markdown in the button text' => '`Opções`'
    }.each do |label, button_text|
      it "refuses #{label}, which WhatsApp does not accept" do
        rule = rule_with_list(valid_params.merge('button_text' => button_text))

        expect(rule).not_to be_valid
        expect(rule.errors[:actions]).to eq([list_error('button_text_format')])
      end
    end

    it 'still saves a rule whose list was stored before the check, as long as the list is unchanged' do
      rule = create(:automation_rule, account: account, actions: [{ action_name: 'send_interactive_list', action_params: [valid_params] }])
      stored = [{ 'action_name' => 'send_interactive_list', 'action_params' => [valid_params.merge('button_text' => '📋 Opções')] }]
      rule.update_column(:actions, stored) # rubocop:disable Rails/SkipsModelValidations

      expect(rule.reload.update(active: false)).to be(true)
      expect(rule.update(actions: [{ 'action_name' => 'send_interactive_list',
                                     'action_params' => [valid_params.merge('button_text' => '📋 Menu')] }])).to be(false)
    end

    it 'accepts an emoji and Markdown in the body' do
      expect(rule_with_list(valid_params.merge('body' => '📋 *Escolha* o _atendimento_:'))).to be_valid
    end

    # The runner sends the first entry of action_params, so anything but one list would either break the
    # validation itself or be saved and never sent.
    {
      'no params' => ->(_list) { [] },
      'params that are a number' => ->(_list) { 7 },
      'params that are a bare object' => ->(list) { list },
      'params that hold text' => ->(_list) { ['Escolha'] },
      'params that hold a second entry' => ->(list) { [list, { 'body' => 'outra' }] }
    }.each do |label, action_params|
      it "refuses an action with #{label}" do
        rule = build(:automation_rule, account: account,
                                       actions: [{ action_name: 'send_interactive_list', action_params: action_params.call(valid_params) }])

        expect(rule).not_to be_valid
        expect(rule.errors[:actions]).to eq([list_error('params_invalid')])
      end
    end
  end

  describe 'Captain conditions' do
    let(:account) { create(:account) }
    let(:rule) do
      build(:automation_rule, account: account, conditions: [
              { 'attribute_key' => 'captain_condition', 'filter_operator' => 'detects',
                'values' => ['the customer wants a refund'], 'query_operator' => nil }
            ])
    end

    it 'is allowed when the account has the Captain Classifier feature' do
      account.enable_features!('captain_classifier')

      expect(rule).to be_valid
    end

    it 'is rejected without the feature' do
      expect(rule).not_to be_valid
      expect(rule.errors[:conditions]).to include('Captain conditions require the Captain Classifier feature.')
    end

    it 'is rejected with an operator Captain does not support' do
      account.enable_features!('captain_classifier')
      rule.conditions.first['filter_operator'] = 'contains'

      expect(rule).not_to be_valid
      expect(rule.errors[:conditions]).to include('Captain conditions support only the detects and does_not_detect operators.')
    end

    it 'is rejected without a description of what to detect' do
      account.enable_features!('captain_classifier')
      rule.conditions.first['values'] = ['']

      expect(rule).not_to be_valid
      expect(rule.errors[:conditions]).to include('Captain conditions need exactly one description of what to detect.')
    end

    it 'is rejected when the description is not given as a list' do
      account.enable_features!('captain_classifier')
      rule.conditions.first['values'] = 'the customer wants a refund'

      expect(rule).not_to be_valid
      expect(rule.errors[:conditions]).to include('Captain conditions need exactly one description of what to detect.')
    end

    it 'is rejected with more than one description' do
      account.enable_features!('captain_classifier')
      rule.conditions.first['values'] = ['the customer wants a refund', 'the customer is angry']

      expect(rule).not_to be_valid
      expect(rule.errors[:conditions]).to include('Captain conditions need exactly one description of what to detect.')
    end

    it 'is rejected when the description is not text' do
      account.enable_features!('captain_classifier')
      rule.conditions.first['values'] = [42]

      expect(rule).not_to be_valid
      expect(rule.errors[:conditions]).to include('Captain conditions need exactly one description of what to detect.')
    end

    it 'accepts a description at the length limit' do
      account.enable_features!('captain_classifier')
      rule.conditions.first['values'] = ['a' * 500]

      expect(rule).to be_valid
    end

    it 'is rejected with a description over the length limit' do
      account.enable_features!('captain_classifier')
      rule.conditions.first['values'] = ['a' * 501]

      expect(rule).not_to be_valid
      expect(rule.errors[:conditions]).to include('Captain condition descriptions can have at most 500 characters.')
    end

    context 'when the feature is revoked after the rule was saved' do
      let(:status_condition) do
        { 'attribute_key' => 'status', 'filter_operator' => 'equal_to', 'values' => ['open'], 'query_operator' => 'AND' }
      end

      before do
        account.enable_features!('captain_classifier')
        rule.save!
        account.disable_features!('captain_classifier')
      end

      it 'can still be deactivated' do
        expect(rule.update(active: false)).to be(true)
      end

      it 'keeps its Captain condition while the rest of the rule changes' do
        rule.assign_attributes(name: 'Renamed', conditions: [status_condition, rule.conditions.first])

        expect(rule).to be_valid
      end

      it 'can drop its Captain condition' do
        rule.conditions = [status_condition.merge('query_operator' => nil)]

        expect(rule).to be_valid
      end

      it 'cannot change what Captain detects' do
        rule.conditions = [rule.conditions.first.merge('values' => ['the customer is angry'])]

        expect(rule).not_to be_valid
        expect(rule.errors[:conditions]).to include('Captain conditions require the Captain Classifier feature.')
      end

      it 'cannot gain another Captain condition' do
        rule.conditions = [rule.conditions.first.merge('query_operator' => 'OR'),
                           rule.conditions.first.merge('values' => ['the customer is angry'])]

        expect(rule).not_to be_valid
      end

      it 'cannot gain a copy of its saved Captain condition' do
        rule.conditions = [rule.conditions.first.merge('query_operator' => 'OR'), rule.conditions.first]

        expect(rule).not_to be_valid
        expect(rule.errors[:conditions]).to include('Captain conditions require the Captain Classifier feature.')
      end
    end
  end

  describe 'execution_delay validations' do
    let(:rule) { build(:automation_rule, account: create(:account)) }

    it 'allows nil (immediate execution)' do
      rule.execution_delay = nil
      expect(rule).to be_valid
    end

    it 'allows delays between 10 minutes and 30 days' do
      rule.execution_delay = 240
      expect(rule).to be_valid
    end

    it 'rejects delays below 10 minutes' do
      rule.execution_delay = 5
      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay]).to be_present
    end

    it 'rejects delays above 30 days' do
      rule.execution_delay = 43_201
      expect(rule).not_to be_valid
    end

    it 'rejects non-integer delays' do
      rule.execution_delay = 10.5
      expect(rule).not_to be_valid
    end

    it 'rejects a delay combined with an attribute_changed condition' do
      rule.execution_delay = 60
      rule.conditions = [{ 'attribute_key' => 'status', 'filter_operator' => 'attribute_changed',
                           'values' => { 'from' => ['open'], 'to' => ['pending'] }, 'query_operator' => nil }]
      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay]).to include('cannot be used with attribute_changed conditions.')
    end

    it 'allows a delayed message rule with a label condition' do
      rule.event_name = 'message_created'
      rule.execution_delay = 60
      rule.conditions = [{ 'attribute_key' => 'labels', 'filter_operator' => 'equal_to',
                           'values' => ['feature'], 'query_operator' => nil }]

      expect(rule).to be_valid
    end

    it 'rejects a delayed conversation-level rule with a label condition' do
      rule.event_name = 'conversation_updated'
      rule.execution_delay = 60
      rule.conditions = [{ 'attribute_key' => 'labels', 'filter_operator' => 'equal_to',
                           'values' => ['feature'], 'query_operator' => nil }]

      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay]).to include('only supports status and inbox conditions for conversation-level events.')
    end

    it 'rejects a delayed conversation-level rule with a mutable non-status condition' do
      rule.event_name = 'conversation_updated'
      rule.execution_delay = 60
      rule.conditions = [{ 'attribute_key' => 'priority', 'filter_operator' => 'equal_to', 'values' => ['urgent'], 'query_operator' => nil }]
      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay]).to include('only supports status and inbox conditions for conversation-level events.')
    end

    # A delayed rule anchors its due time on `waiting_since` or on the message's creation and dedupes its
    # episode by message id, and an edit has neither: an edit of an hour-old message would be overdue the
    # moment it armed, and a second edit of the same message could not arm at all. Refused until the
    # scheduling knows about edits, rather than armed on an anchor that does not describe it (#648).
    it 'rejects a delayed message_edited rule with a content condition' do
      rule.event_name = 'message_edited'
      rule.execution_delay = 60
      rule.conditions = [{ 'attribute_key' => 'content', 'filter_operator' => 'contains', 'values' => ['orçamento'], 'query_operator' => nil }]
      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay]).to include('is not supported for rules triggered by an edit.')
    end

    # The conditions are not what makes it unsupported: the anchor is. An inbox filter would otherwise
    # walk through the whitelist written for conversation-level events.
    it 'rejects a delayed message_edited rule whose conditions are all whitelisted' do
      rule.event_name = 'message_edited'
      rule.execution_delay = 60
      rule.conditions = [{ 'attribute_key' => 'inbox_id', 'filter_operator' => 'equal_to', 'values' => [1], 'query_operator' => nil }]
      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay]).to include('is not supported for rules triggered by an edit.')
    end

    it 'rejects a delayed message_edited rule with no conditions at all' do
      rule.event_name = 'message_edited'
      rule.execution_delay = 60
      rule.conditions = []
      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay]).to include('is not supported for rules triggered by an edit.')
    end

    it 'lets an inactivity wait filter on a mutable attribute, which a status episode cannot' do
      rule.event_name = 'conversation_updated'
      rule.execution_delay = 60
      rule.execution_delay_trigger = 'inactivity'
      rule.conditions = [{ 'attribute_key' => 'assignee_id', 'filter_operator' => 'is_present', 'values' => [], 'query_operator' => nil }]

      expect(rule).to be_valid
    end

    it 'still refuses attribute_changed on an inactivity wait, which the fire-time re-check cannot answer' do
      rule.event_name = 'conversation_updated'
      rule.execution_delay = 60
      rule.execution_delay_trigger = 'inactivity'
      rule.conditions = [{ 'attribute_key' => 'status', 'filter_operator' => 'attribute_changed', 'values' => ['resolved'], 'query_operator' => nil }]

      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay]).to include('cannot be used with attribute_changed conditions.')
    end

    it 'rejects a trigger the scheduler has no episode for' do
      rule.execution_delay = 60
      rule.execution_delay_trigger = 'whenever'

      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay_trigger]).to be_present
    end

    it 'rejects a trigger without a wait to anchor' do
      rule.event_name = 'conversation_updated'
      rule.execution_delay = nil
      rule.execution_delay_trigger = 'inactivity'

      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay_trigger]).to include('requires an execution delay.')
    end

    it 'rejects an inactivity trigger on a message event' do
      rule.event_name = 'message_created'
      rule.execution_delay = 60
      rule.execution_delay_trigger = 'inactivity'

      expect(rule).not_to be_valid
      expect(rule.errors[:execution_delay_trigger]).to include('is only supported for conversation_updated rules.')
    end

    it 'allows a delayed conversation-level rule with only status conditions' do
      rule.event_name = 'conversation_updated'
      rule.execution_delay = 60
      rule.conditions = [{ 'attribute_key' => 'status', 'filter_operator' => 'equal_to', 'values' => ['pending'], 'query_operator' => nil }]
      expect(rule).to be_valid
    end

    it 'allows a delayed conversation_created rule (arms on creation)' do
      rule.event_name = 'conversation_created'
      rule.execution_delay = 10
      rule.conditions = [{ 'attribute_key' => 'status', 'filter_operator' => 'equal_to', 'values' => ['open'], 'query_operator' => nil }]
      expect(rule).to be_valid
    end

    it 'allows a delayed conversation-level rule scoped by status and inbox (immutable)' do
      rule.event_name = 'conversation_updated'
      rule.execution_delay = 60
      rule.conditions = [{ 'attribute_key' => 'status', 'filter_operator' => 'equal_to', 'values' => ['pending'], 'query_operator' => 'AND' },
                         { 'attribute_key' => 'inbox_id', 'filter_operator' => 'equal_to', 'values' => [1], 'query_operator' => nil }]
      expect(rule).to be_valid
    end

    it 'allows a delayed message_created rule with a non-status condition' do
      rule.event_name = 'message_created'
      rule.execution_delay = 60
      rule.conditions = [{ 'attribute_key' => 'message_type', 'filter_operator' => 'equal_to', 'values' => ['outgoing'], 'query_operator' => nil }]
      expect(rule).to be_valid
    end
  end

  describe 'discarding stale pending executions on edit' do
    let(:account) { create(:account) }
    let(:conversation) { create(:conversation, account: account, status: :pending) }
    let(:status_condition) { { 'attribute_key' => 'status', 'filter_operator' => 'equal_to', 'values' => ['pending'], 'query_operator' => nil } }
    let(:rule) do
      create(:automation_rule, account: account, event_name: 'conversation_updated', execution_delay: 60,
                               conditions: [status_condition], actions: [{ 'action_name' => 'add_label', 'action_params' => ['stale'] }])
    end

    before { AutomationRulePendingExecution.schedule(rule: rule, conversation: conversation) }

    it 'discards armed rows when the actions change' do
      rule.update!(actions: [{ 'action_name' => 'add_label', 'action_params' => ['urgent'] }])
      expect(rule.pending_executions.pending).to be_empty
    end

    it 'discards armed rows when the delay changes' do
      rule.update!(execution_delay: 120)
      expect(rule.pending_executions.pending).to be_empty
    end

    it 'discards armed rows when the rule is deactivated, so reactivating cannot resurrect them' do
      rule.update!(active: false)
      expect(rule.pending_executions.armed).to be_empty

      rule.update!(active: true)
      expect(rule.pending_executions.armed).to be_empty
    end

    it 'discards a stale processing row that the sweep would otherwise reclaim' do
      rule.pending_executions.first.update!(status: :processing)
      rule.update!(actions: [{ 'action_name' => 'add_label', 'action_params' => ['urgent'] }])
      expect(rule.pending_executions.armed).to be_empty
    end

    it 'leaves an executing row alone because its actions are already in flight' do
      rule.pending_executions.first.update!(status: :executing)
      rule.update!(actions: [{ 'action_name' => 'add_label', 'action_params' => ['urgent'] }])
      expect(rule.pending_executions.executing.count).to eq(1)
    end

    it 'frees the episode slot so the new definition re-arms for the same episode' do
      rule.update!(actions: [{ 'action_name' => 'add_label', 'action_params' => ['urgent'] }])
      AutomationRulePendingExecution.schedule(rule: rule, conversation: conversation)
      expect(rule.pending_executions.pending.count).to eq(1)
    end

    it 'leaves armed rows untouched on a name-only edit' do
      rule.update!(name: 'Renamed rule')
      expect(rule.pending_executions.pending.count).to eq(1)
    end
  end

  # The API accepts `contains`/`does_not_contain` on the inbox since #1121, and the editor shows them as
  # equal_to/not_equal_to: stored as those since the system inbox went (#1138).
  describe 'inbox operator aliases' do
    let(:account) { create(:account) }
    let(:inbox) { create(:inbox, account: account) }

    def condition(operator)
      { 'attribute_key' => 'inbox_id', 'filter_operator' => operator, 'values' => [inbox.id], 'query_operator' => nil }
    end

    def custom_inbox_id = condition('does_not_contain').merge('custom_attribute_type' => 'conversation_attribute')

    it 'stores them as the operators the editor shows, and leaves a custom attribute called inbox_id alone' do
      rule = create(:automation_rule, account: account, event_name: 'conversation_created',
                                      conditions: [condition('contains').merge('query_operator' => 'and'), custom_inbox_id],
                                      actions: [{ 'action_name' => 'add_label', 'action_params' => ['x'] }])

      expect(rule.reload.conditions.pluck('filter_operator')).to eq(%w[equal_to does_not_contain])
    end

    # An older web process can still write the alias while a deploy rolls out.
    it 'reads an alias stored by another writer as the operator, and evaluates the rule' do
      rule = create(:automation_rule, account: account, event_name: 'conversation_created', conditions: [condition('equal_to')],
                                      actions: [{ 'action_name' => 'add_label', 'action_params' => ['x'] }])
      rule.update_column(:conditions, [condition('contains')]) # rubocop:disable Rails/SkipsModelValidations

      expect(rule.reload.conditions.first['filter_operator']).to eq('equal_to')
      expect(AutomationRules::ConditionValidationService.new(rule).perform).to be(true)
    end

    it 'does not discard armed waits when a client sends the alias of what is stored' do
      rule = create(:automation_rule, account: account, event_name: 'conversation_updated', execution_delay: 60,
                                      conditions: [condition('not_equal_to')], actions: [{ 'action_name' => 'add_label', 'action_params' => ['x'] }])
      AutomationRulePendingExecution.schedule(rule: rule, conversation: create(:conversation, account: account, status: :pending))

      rule.update!(conditions: [condition('does_not_contain')])

      expect(rule.reload.conditions.first['filter_operator']).to eq('not_equal_to')
      expect(rule.pending_executions.pending.count).to eq(1)
    end

    # #1142: the alias is what is stored, and a save writes the operator it stands for.
    it 'does not discard armed waits when only the name of a rule stored with an alias changes' do
      rule = create(:automation_rule, account: account, event_name: 'conversation_updated', execution_delay: 60,
                                      conditions: [condition('equal_to')], actions: [{ 'action_name' => 'add_label', 'action_params' => ['x'] }])
      rule.update_column(:conditions, [condition('contains')]) # rubocop:disable Rails/SkipsModelValidations
      AutomationRulePendingExecution.schedule(rule: rule, conversation: create(:conversation, account: account, status: :pending))

      described_class.find(rule.id).update!(name: 'Outro nome')

      expect(rule.reload.name).to eq('Outro nome')
      expect(rule.read_attribute(:conditions).first['filter_operator']).to eq('equal_to')
      expect(rule.pending_executions.pending.count).to eq(1)
    end
  end

  describe 'whatsapp template action validation' do
    let(:account) { create(:account) }
    let(:whatsapp_inbox) { create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false).inbox }
    let(:template_params) do
      { inbox_id: whatsapp_inbox.id, content: 'Hello',
        template_params: { name: 'ticket_status_updated', language: 'en', processed_params: { body: { name: 'Ana', ticket_id: '42' } } } }
    end
    let(:rule) { rule_with(template_params[:template_params]) }

    def rule_with(template)
      build(:automation_rule, account: account,
                              actions: [{ action_name: 'send_whatsapp_template', action_params: [template_params.merge(template_params: template)] }])
    end

    it 'accepts a template from a WhatsApp inbox of the account' do
      expect(rule).to be_valid
    end

    it 'rejects an inbox that is not a WhatsApp inbox of the account' do
      template_params[:inbox_id] = create(:inbox, account: account).id

      expect(rule).not_to be_valid
      expect(rule.errors[:actions]).to include('WhatsApp template actions need a WhatsApp inbox, a template and its message.')
    end

    it 'still deactivates a saved rule after its WhatsApp inbox is deleted' do
      rule.save!
      whatsapp_inbox.delete

      expect(rule.reload.update(active: false)).to be(true)
    end

    it 'rejects a template that is not approved in the inbox for that language' do
      expect(rule_with(name: 'ticket_status_updated', language: 'fr', processed_params: { body: { name: 'Ana', ticket_id: '42' } })).not_to be_valid
    end

    it 'rejects missing, empty or malformed values for the template variables' do
      expect(rule_with(name: 'ticket_status_updated', language: 'en')).not_to be_valid
      expect(rule_with(name: 'ticket_status_updated', language: 'en', processed_params: { body: { name: 'Ana', ticket_id: '' } })).not_to be_valid
      expect(rule_with(name: 'ticket_status_updated', language: 'en', processed_params: { body: %w[Ana 42] })).not_to be_valid
    end

    it 'requires the header values the template needs' do
      whatsapp_inbox.channel.update!(message_templates: [
                                       { 'name' => 'promo', 'language' => 'en', 'status' => 'APPROVED',
                                         'components' => [{ 'type' => 'HEADER', 'format' => 'IMAGE' }] },
                                       { 'name' => 'notice', 'language' => 'en', 'status' => 'APPROVED',
                                         'components' => [{ 'type' => 'HEADER', 'format' => 'TEXT', 'text' => 'Hi {{1}}' }] }
                                     ])

      expect(rule_with(name: 'promo', language: 'en', processed_params: { header: { media_type: 'image' } })).not_to be_valid
      expect(rule_with(name: 'promo', language: 'en',
                       processed_params: { header: { media_url: 'https://example.com/a.png', media_type: 'image' } })).to be_valid
      expect(rule_with(name: 'notice', language: 'en', processed_params: {})).not_to be_valid
      expect(rule_with(name: 'notice', language: 'en', processed_params: { header: { '1' => 'Ana' } })).to be_valid
    end
  end
end

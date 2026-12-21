require 'rails_helper'

RSpec.describe CustomAttributeActivityMessageHandler do
  let(:account) { create(:account) }
  let(:agent) { create(:user, account: account, name: 'Ana') }
  let(:conversation) { create(:conversation, account: account, custom_attributes: { 'plan' => 'Basic' }) }

  before do
    create(:custom_attribute_definition, account: account, attribute_model: 'conversation_attribute',
                                         attribute_key: 'plan', attribute_display_name: 'Customer plan', attribute_display_type: 'list',
                                         attribute_values: %w[Basic Pro])
    conversation
    Current.user = agent
  end

  after { Current.reset }

  def activity_jobs
    ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job['job_class'] == 'Conversations::ActivityMessageJob' }
  end

  def custom_attribute_activities
    activity_jobs.map { |job| ActiveJob::Arguments.deserialize(job['arguments']).last }
                 .select { |params| params.dig(:content_attributes, :activity, :type) == 'conversation_custom_attribute_changed' }
  end

  it 'names the author, the attribute and both values when a value changes' do
    conversation.update!(custom_attributes: { 'plan' => 'Pro' })

    expect(custom_attribute_activities).to contain_exactly(
      hash_including(
        content: 'Ana changed Customer plan from Basic to Pro',
        content_attributes: { activity: { type: 'conversation_custom_attribute_changed', attribute_key: 'plan',
                                          previous_value: 'Basic', value: 'Pro' } }
      )
    )
  end

  it 'uses the removal form, with the old value, when the attribute is deleted' do
    conversation.update!(custom_attributes: {})

    expect(custom_attribute_activities.map { |params| params[:content] }).to eq(['Ana removed Customer plan (was Basic)'])
  end

  it 'falls back to the raw key when the account has no definition for it' do
    conversation.update!(custom_attributes: { 'plan' => 'Basic', 'no_definition' => 'abc' })

    expect(custom_attribute_activities.map { |params| params[:content] }).to eq(['Ana set no_definition to abc'])
  end

  it 'leaves one line per attribute when a save changes several' do
    conversation.update!(custom_attributes: { 'plan' => 'Pro', 'note' => 'short' })

    expect(custom_attribute_activities.map { |params| params[:content] })
      .to contain_exactly('Ana changed Customer plan from Basic to Pro', 'Ana set note to short')
  end

  it 'records nothing when the save keeps every value' do
    conversation.update!(custom_attributes: { 'plan' => 'Basic' }, priority: 'high')

    expect(custom_attribute_activities).to be_empty
  end

  it 'ignores a contact attribute change' do
    conversation.contact.update!(custom_attributes: { 'plan' => 'Pro' })

    expect(custom_attribute_activities).to be_empty
  end

  it 'shows a checkbox as a word, a date as a calendar day and truncates a long text' do
    create(:custom_attribute_definition, account: account, attribute_model: 'conversation_attribute',
                                         attribute_key: 'vip', attribute_display_name: 'VIP', attribute_display_type: 'checkbox')
    create(:custom_attribute_definition, account: account, attribute_model: 'conversation_attribute',
                                         attribute_key: 'since', attribute_display_name: 'Since', attribute_display_type: 'date')
    long_text = "START#{'x' * 990}END"

    I18n.with_locale(:pt_BR) do
      conversation.update!(custom_attributes: { 'plan' => 'Basic', 'vip' => true, 'since' => '2026-03-15T03:00:00.000Z', 'note' => long_text })
    end

    contents = custom_attribute_activities.map { |params| params[:content] }
    expect(contents).to include('Ana definiu VIP como Sim', 'Ana definiu Since como 15/03/2026')
    long_line = contents.find { |content| content.include?('START') }
    expect(long_line).not_to include('END')
    expect(long_line.length).to be < 300
    expect(custom_attribute_activities.find { |params| params.dig(:content_attributes, :activity, :attribute_key) == 'note' }
             .dig(:content_attributes, :activity, :value)).to eq(long_text)
  end

  it 'names the system when an automation rule makes the change' do
    Current.user = nil
    Current.executed_by = create(:automation_rule, account: account)

    conversation.update!(custom_attributes: { 'plan' => 'Pro' })

    expect(custom_attribute_activities.map { |params| params[:content] })
      .to eq(["#{I18n.t('automation.system_name')} changed Customer plan from Basic to Pro"])
  end

  it 'names the agent bot that called the API' do
    Current.user = create(:agent_bot, name: 'Helper bot')

    conversation.update!(custom_attributes: { 'plan' => 'Pro' })

    expect(custom_attribute_activities.map { |params| params[:content] }).to eq(['Helper bot changed Customer plan from Basic to Pro'])
  end

  it 'names the contact when the widget sets the value' do
    Current.user = nil
    Current.contact = conversation.contact

    conversation.update!(custom_attributes: { 'plan' => 'Pro' })

    expect(custom_attribute_activities.map { |params| params[:content] })
      .to eq(["#{conversation.contact.name} changed Customer plan from Basic to Pro"])
  end

  it 'records nothing when nobody is behind the write' do
    Current.user = nil

    conversation.update!(custom_attributes: { 'plan' => 'Pro' })

    expect(custom_attribute_activities).to be_empty
  end
end

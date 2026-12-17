# Validations of what only the fork has (group type conditions, scheduled messages, interactive
# lists, the inactivity trigger of a delayed rule). They live apart from the model so upstream's own validations in
# AutomationRule stay as upstream wrote them.
module AutomationRuleForkValidations
  extend ActiveSupport::Concern

  included do
    validate :group_type_condition_values
    validate :scheduled_message_params
    validate :interactive_list_params
    validate :execution_delay_trigger_supported_event
  end

  private

  def group_type_condition_values
    return if AutomationRules::GroupTypeCondition.valid?(conditions, event_name, account)

    errors.add(:conditions, AutomationRules::GroupTypeCondition::ERROR)
  end

  def scheduled_message_params
    return if actions.blank?

    actions.each do |action|
      next unless action['action_name'] == 'create_scheduled_message'

      validate_scheduled_message_action(action)
    end
  end

  def validate_scheduled_message_action(action)
    params = action['action_params']&.first || {}
    delay_minutes = params['delay_minutes'].to_i

    unless delay_minutes.between?(1, AutomationRule::MAX_SCHEDULED_MESSAGE_DELAY_MINUTES)
      errors.add(:actions, I18n.t('errors.automation.scheduled_message.delay_out_of_range'))
    end

    has_content = params['content'].present?
    has_attachment = params['blob_id'].present?
    has_template = params['template_params'].present?
    return if has_content || has_attachment || has_template

    errors.add(:actions, I18n.t('errors.automation.scheduled_message.content_attachment_or_template_required'))
  end

  # A list saved before a check existed stays as it is until the admin edits it, so the rule can still
  # be turned off or have its other fields changed.
  def interactive_list_params
    return if actions.blank?

    saved = new_record? ? [] : Array(actions_was)
    actions.each do |action|
      next unless action['action_name'] == 'send_interactive_list'
      next if saved.include?(action)

      error = AutomationRules::InteractiveListParams.new(action['action_params']).error
      errors.add(:actions, I18n.t("errors.automation.interactive_list.#{error}")) if error
    end
  end

  # The trigger describes how a wait is anchored, so it means nothing without a wait, and inactivity
  # is about the conversation rather than about a message.
  def execution_delay_trigger_supported_event
    return if execution_delay_trigger.blank?

    errors.add(:execution_delay_trigger, 'requires an execution delay.') if execution_delay.blank?
    errors.add(:execution_delay_trigger, 'is only supported for conversation_updated rules.') if event_name != 'conversation_updated'
  end
end

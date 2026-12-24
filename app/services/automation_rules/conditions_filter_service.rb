require 'json'

class AutomationRules::ConditionsFilterService < FilterService
  ATTRIBUTE_MODEL = 'contact_attribute'.freeze

  def initialize(rule, conversation = nil, options = {})
    super([], nil)
    # assign rule, conversation and account to instance variables
    @rule = rule
    @conversation = conversation
    @account = conversation.account

    # setup filters from json file
    file = File.read('./lib/filters/filter_keys.yml')
    @filters = YAML.safe_load(file)

    @conversation_filters = @filters['conversations']
    @contact_filters = @filters['contacts']
    @message_filters = @filters['messages']

    @options = options
    @changed_attributes = options[:changed_attributes]
  end

  # Captain is asked only when its answer can change the outcome. AND and OR never negate a condition,
  # so a rule that gives the same result with every Captain condition unmet and met gives that result
  # whatever Captain would answer.
  def perform
    return false if group_system_inbox? || !rule_valid?
    return matches?({}) if captain_indexes.empty?

    unmet_result = matches?(captain_indexes.index_with(false))
    return unmet_result if unmet_result == matches?(captain_indexes.index_with(true))

    matches?(Captain::AutomationConditionService.new(
      conditions: @rule.conditions, conversation: @conversation, message: @options[:message]
    ).perform)
  rescue StandardError => e
    Rails.logger.error "Error in AutomationRules::ConditionsFilterService: #{e.message}"
    Rails.logger.info "AutomationRules::ConditionsFilterService failed while processing rule #{@rule.id} for conversation #{@conversation.id}"
    false
  end

  # No rule acts on a conversation of the WhatsApp groups system inbox (#1138): a group the upgrade has
  # not moved yet still receives there, unseen, and its inbox is no inbox a rule names.
  def group_system_inbox? = Whatsapp::Groups::SystemInbox.system?(@conversation&.inbox)

  def rule_valid?
    is_valid = AutomationRules::ConditionValidationService.new(@rule).perform
    Rails.logger.info "Automation rule condition validation failed for rule id: #{@rule.id}" unless is_valid
    @rule.authorization_error! unless is_valid

    is_valid
  end

  def filter_operation(query_hash, current_index)
    if query_hash[:filter_operator] == 'starts_with'
      @filter_values["value_#{current_index}"] = "#{string_filter_values(query_hash)}%"
      like_filter_string(query_hash[:filter_operator], current_index)
    else
      super
    end
  end

  def apply_filter(query_hash, current_index)
    # A condition that names an account attribute says so in custom_attribute_type. The standard keys
    # are resolved first below, and message keys are not reserved names -- CustomAttributeDefinition
    # only guards the conversation and contact ones -- so an account attribute called `sender_id` or
    # `content` would otherwise be answered by the message column instead, silently.
    return apply_custom_attribute_filter(query_hash, current_index) if query_hash['custom_attribute_type'].present?

    conversation_filter = @conversation_filters[query_hash['attribute_key']]
    contact_filter = @contact_filters[query_hash['attribute_key']]
    message_filter = @message_filters[query_hash['attribute_key']]

    if query_hash['attribute_key'] == Captain::AutomationConditionService::ATTRIBUTE_KEY
      @query_string += captain_query_string(query_hash, current_index)
    elsif conversation_filter
      @query_string += conversation_query_string('conversations', conversation_filter, query_hash.with_indifferent_access, current_index)
    elsif contact_filter
      @query_string += contact_query_string(contact_filter, query_hash.with_indifferent_access, current_index)
    elsif message_filter
      @query_string += message_query_string(message_filter, query_hash.with_indifferent_access, current_index)
    else
      apply_custom_attribute_filter(query_hash, current_index)
    end
  end

  # custom_attribute_query answers '' when the account has no attribute by that name, so the missing
  # case needs no guard of its own here.
  def apply_custom_attribute_filter(query_hash, current_index)
    # send table name according to attribute key right now we are supporting contact based custom attribute filter
    @query_string += custom_attribute_query(query_hash.with_indifferent_access, query_hash['custom_attribute_type'], current_index)
  end

  # Captain's answer is bound as a boolean so it takes part in the AND/OR chain like any SQL condition.
  def captain_query_string(query_hash, current_index)
    @filter_values["value_#{current_index}"] = @captain_answers[current_index]
    " :value_#{current_index} #{query_hash['query_operator']} "
  end

  def message_query_string(current_filter, query_hash, current_index)
    attribute_key = query_hash['attribute_key']
    query_operator = query_hash['query_operator']

    return sender_id_query_string(query_hash, current_index) if attribute_key == 'sender_id'

    attribute_key = 'processed_message_content' if attribute_key == 'content'
    attribute_key = 'private' if attribute_key == 'private_note'

    filter_operator_value = filter_operation(query_hash, current_index)

    case current_filter['attribute_type']
    when 'standard'
      if current_filter['data_type'] == 'text'
        " LOWER(#{Message.column_text_sql(attribute_key)}) #{filter_operator_value} #{query_operator} "
      else
        " messages.#{attribute_key} #{filter_operator_value} #{query_operator} "
      end
    end
  end

  # The Sender condition offers agents, so it has to mean an agent. messages.sender_id is polymorphic
  # and contacts, users and bots number their rows independently, so an id on its own is satisfied by
  # the contact that happens to hold it too, firing a rule about one agent for a stranger.
  def sender_id_query_string(query_hash, current_index)
    membership = filter_operation(query_hash.merge('filter_operator' => 'equal_to'), current_index)
    clause = "(messages.sender_type = 'User' AND messages.sender_id #{membership})"
    clause = "NOT #{clause}" if query_hash['filter_operator'] == 'not_equal_to'
    " #{clause} #{query_hash['query_operator']} "
  end

  # This will be used in future for contact automation rule
  def contact_query_string(current_filter, query_hash, current_index)
    attribute_key = query_hash['attribute_key']
    query_operator = query_hash['query_operator']

    filter_operator_value = filter_operation(query_hash, current_index)

    case current_filter['attribute_type']
    when 'additional_attributes'
      " contacts.additional_attributes ->> '#{attribute_key}' #{filter_operator_value} #{query_operator} "
    when 'standard'
      " contacts.#{attribute_key} #{filter_operator_value} #{query_operator} "
    end
  end

  def conversation_query_string(table_name, current_filter, query_hash, current_index)
    attribute_key = query_hash['attribute_key']
    query_operator = query_hash['query_operator']

    if attribute_key == 'assignee_id' && query_hash['filter_operator'].in?(%w[is_present is_not_present])
      return assignee_presence_filter(table_name, query_hash)
    end

    return " #{tag_filter_query(query_hash, current_index)} " if attribute_key == 'labels'

    return group_type_off_query_string(query_hash, current_index) if AutomationRules::GroupTypeCondition.off?(attribute_key)

    filter_operator_value = filter_operation(query_hash, current_index)

    case current_filter['attribute_type']
    when 'additional_attributes'
      " #{table_name}.additional_attributes ->> '#{attribute_key}' #{filter_operator_value} #{query_operator} "
    when 'standard'
      " #{table_name}.#{attribute_key} #{filter_operator_value} #{query_operator} "
    end
  end

  private

  # Groups turned off (#1049): bound as a boolean, like Captain's answer (AutomationRules::GroupTypeCondition).
  def group_type_off_query_string(query_hash, current_index)
    @filter_values["value_#{current_index}"] = AutomationRules::GroupTypeCondition.individual_matches?(query_hash)
    " :value_#{current_index} #{query_hash['query_operator']} "
  end

  def captain_indexes
    @captain_indexes ||= @rule.conditions.each_index.select do |index|
      @rule.conditions[index]['attribute_key'] == Captain::AutomationConditionService::ATTRIBUTE_KEY
    end
  end

  def matches?(captain_answers)
    @captain_answers = captain_answers
    @query_string = ''
    @filter_values = {}

    chained_conditions.each_with_index do |query_hash, current_index|
      next @query_string += attribute_changed_query_string(query_hash, current_index) if attribute_changed?(query_hash)

      apply_filter(query_hash, current_index)
    end

    base_relation.where(@query_string, @filter_values.with_indifferent_access).any?
  end

  def attribute_changed?(query_hash) = query_hash['filter_operator'] == 'attribute_changed'

  # Only the event can answer attribute_changed, so its answer is bound as a boolean in the condition's own
  # place and the chain keeps SQL's precedence (#468). An attribute the event does not carry did not change.
  def attribute_changed_query_string(query_hash, current_index)
    change = @changed_attributes.to_h.with_indifferent_access[query_hash['attribute_key']].presence
    @filter_values["value_#{current_index}"] =
      change.present? && change[0].in?(query_hash['values']['from']) && change[1].in?(query_hash['values']['to'])
    " :value_#{current_index} #{query_hash['query_operator']} "
  end

  # A rule may be saved with the operator missing between two conditions or left over after the last one.
  # One with attribute_changed used to run like that, so its operators are lined up into the N - 1 the
  # chain needs. Any other rule keeps the query it always had.
  def chained_conditions
    conditions = @rule.conditions
    return conditions if conditions.none? { |query_hash| attribute_changed?(query_hash) }

    operators = conditions.pluck('query_operator').compact_blank
    conditions.each_with_index.map do |query_hash, index|
      query_hash.merge('query_operator' => index == conditions.size - 1 ? nil : operators[index] || 'AND')
    end
  end

  def filter_config
    {
      entity: 'Conversation',
      table_name: 'conversations'
    }
  end

  def base_relation
    records = Conversation.where(id: @conversation.id).joins(
      'LEFT OUTER JOIN contacts on conversations.contact_id = contacts.id'
    ).joins(
      'LEFT OUTER JOIN messages on messages.conversation_id = conversations.id'
    )

    records = records.where(messages: { id: @options[:message].id }) if @options[:message].present?
    records
  end
end

# Checks the `action_params` of a `send_interactive_list` action against WhatsApp's limits for an
# interactive list. A list WhatsApp would refuse is refused here, while the admin is still looking at it,
# rather than failing on every contact it is sent to. `error` names the first problem found, as a key
# under `errors.automation.interactive_list`, or nil when the list is valid.
class AutomationRules::InteractiveListParams
  LIMITS = AutomationRules::InteractiveListService
  # WhatsApp refuses a list whose button label carries an emoji or Markdown. Keycaps and flags are
  # emoji made of characters that are not pictographs on their own, hence the extra classes.
  BUTTON_EMOJI = /[\p{Extended_Pictographic}\p{Regional_Indicator}\u{FE0F}\u{20E3}]/
  BUTTON_MARKDOWN = /[*_~`]/

  def initialize(action_params)
    @action_params = action_params
  end

  # The runner sends the first entry alone, so the action takes exactly one list: anything else would
  # either not be a list or be saved and never sent.
  def error
    return 'params_invalid' unless @action_params.is_a?(Array) && @action_params.size == 1 && @action_params.first.is_a?(Hash)

    @params = @action_params.first
    body_error || button_text_error || items_error
  end

  private

  # Each field is checked as stored, so a number or an object never passes as its string form and
  # then breaks the sender, which calls String methods on it.
  def body_error
    body = @params['body']
    return 'body_required' unless body.is_a?(String) && body.present?

    'body_too_long' if body.length > LIMITS::MAX_BODY_LENGTH
  end

  def button_text_error
    button_text = @params['button_text']
    return 'button_text_required' unless button_text.is_a?(String) && button_text.present?

    return 'button_text_too_long' if button_text.length > LIMITS::MAX_BUTTON_TEXT_LENGTH

    'button_text_format' if button_text.match?(BUTTON_EMOJI) || button_text.match?(BUTTON_MARKDOWN)
  end

  def items_error
    items = @params['items']
    return 'items_count' unless items.is_a?(Array) && items.size.between?(1, LIMITS::MAX_ITEMS)
    return 'items_invalid' unless items.all? { |item| valid_item_shape?(item) }

    titles_error(items.map { |item| item['title'].strip }) || descriptions_error(items)
  end

  def valid_item_shape?(item)
    item.is_a?(Hash) && item['title'].is_a?(String) && (item['description'].nil? || item['description'].is_a?(String))
  end

  def titles_error(titles)
    return 'item_title_required' if titles.any?(&:blank?)
    return 'item_title_too_long' if titles.any? { |title| title.length > LIMITS::MAX_TITLE_LENGTH }

    # The reply comes back as the title and the content condition compares without case, so two titles
    # that differ only in case could not be told apart.
    'item_titles_not_unique' if titles.map(&:downcase).uniq.size != titles.size
  end

  def descriptions_error(items)
    'item_description_too_long' if items.any? { |item| item['description'].to_s.length > LIMITS::MAX_DESCRIPTION_LENGTH }
  end
end

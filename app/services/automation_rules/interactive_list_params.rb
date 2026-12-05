# Checks the params of a `send_interactive_list` action against WhatsApp's limits for an interactive
# list. A list WhatsApp would refuse is refused here, while the admin is still looking at it, rather than
# failing on every contact it is sent to. `error` names the first problem found, as a key under
# `errors.automation.interactive_list`, or nil when the list is valid.
class AutomationRules::InteractiveListParams
  LIMITS = AutomationRules::InteractiveListService

  def initialize(params)
    @params = params
  end

  def error
    return 'body_required' unless @params.is_a?(Hash)

    body_error || button_text_error || items_error
  end

  private

  def body_error
    body = @params['body'].to_s
    return 'body_required' if body.blank?

    'body_too_long' if body.length > LIMITS::MAX_BODY_LENGTH
  end

  def button_text_error
    button_text = @params['button_text'].to_s
    return 'button_text_required' if button_text.blank?

    'button_text_too_long' if button_text.length > LIMITS::MAX_BUTTON_TEXT_LENGTH
  end

  def items_error
    items = @params['items']
    return 'items_count' unless items.is_a?(Array) && items.size.between?(1, LIMITS::MAX_ITEMS)
    return 'items_invalid' unless items.all?(Hash)

    titles_error(items.map { |item| item['title'].to_s.strip }) || descriptions_error(items)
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

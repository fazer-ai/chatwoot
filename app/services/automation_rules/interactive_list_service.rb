# Sends the menu an automation rule configures with `send_interactive_list`: a body, the label of the
# button that opens the list, and up to ten options, each a title and an optional description.
#
# A WhatsApp Cloud or 360dialog inbox gets a real interactive list (an `input_select` message, which
# their providers turn into `type: list` because `button_text` is set). Every other channel either has
# no list at all (Baileys, Z-API, the session providers, e-mail, SMS) or caps its options in its own
# way, so it gets the same menu as numbered text, which reads fine anywhere.
#
# The body is checked after its Liquid is rendered, since that is what WhatsApp receives: a body that
# renders empty or over WhatsApp's limit (a long contact name, an unset attribute) would make it refuse
# the list, so that contact gets the numbered text instead, which a text message can always carry.
#
# A tap on an option comes back as an incoming message whose content is the option's title
# (`interactive.list_reply.title`, see Whatsapp::IncomingMessageServiceHelpers::CONTENT_PATHS), so a
# "message content equal to <title>" condition picks it up. That is why the rule requires the titles to
# be unique, and why each row's id is its title.
class AutomationRules::InteractiveListService
  # WhatsApp's own limits for an interactive list message.
  MAX_ITEMS = 10
  MAX_TITLE_LENGTH = 24
  MAX_DESCRIPTION_LENGTH = 72
  MAX_BUTTON_TEXT_LENGTH = 20
  MAX_BODY_LENGTH = 1024
  LIST_PROVIDERS = %w[whatsapp_cloud default].freeze

  def initialize(rule:, conversation:, params:)
    @rule = rule
    @conversation = conversation
    @params = params.with_indifferent_access
  end

  def perform
    message = build_list_message
    # The same render Liquidable runs at create, done now so the final body can be checked first. It
    # marks the message rendered, so the create callback does not render it a second time.
    message.send(:process_liquid_in_content)
    return create_text_message(message.content.to_s.strip.present?) unless list_supported? && list_body_fits?(message)

    message.save!
    message
  end

  private

  def list_supported?
    channel = @conversation.inbox.channel
    channel.is_a?(Channel::Whatsapp) && LIST_PROVIDERS.include?(channel.provider)
  end

  def list_body_fits?(message)
    body = message.outgoing_content.to_s
    body.strip.present? && body.length <= MAX_BODY_LENGTH
  end

  # Built here and not through Messages::MessageBuilder: the builder replaces `content_attributes`
  # with the automation rule id alone, which would drop the items and the button text.
  # Built apart from `@conversation.messages` so that a body sent as text leaves no unsaved list behind.
  def build_list_message
    Message.new(
      conversation: @conversation,
      account_id: @conversation.account_id,
      inbox_id: @conversation.inbox_id,
      message_type: :outgoing,
      content: @params[:body],
      content_type: :input_select,
      content_attributes: {
        items: items.map { |item| list_item(item) },
        button_text: @params[:button_text],
        automation_rule_id: @rule.id
      }
    )
  end

  # The text message renders its own Liquid at create, so it gets the raw body: a body rendered here and
  # rendered again there would run whatever template syntax a contact's name or attribute carries.
  def create_text_message(body_renders_text)
    params = { content: numbered_text(body_renders_text), private: false, content_attributes: { automation_rule_id: @rule.id } }
    Messages::MessageBuilder.new(nil, @conversation, params).perform
  end

  # The title is sent stripped, the form the rule's validation measured and compared for duplicates.
  def list_item(item)
    title = item[:title].strip
    list_item = { title: title, value: title }
    list_item[:description] = item[:description] if item[:description].present?
    list_item
  end

  # A body that renders empty is left out, so the options stand on their own.
  def numbered_text(body_renders_text)
    lines = items.each_with_index.map do |item, index|
      line = "#{index + 1}. #{item[:title].strip}"
      item[:description].present? ? "#{line} - #{item[:description]}" : line
    end
    body = body_renders_text ? @params[:body] : nil
    [body, lines.join("\n")].compact.join("\n\n")
  end

  def items
    Array(@params[:items]).map(&:with_indifferent_access)
  end
end

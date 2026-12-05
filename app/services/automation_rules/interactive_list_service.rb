# Sends the menu an automation rule configures with `send_interactive_list`: a body, the label of the
# button that opens the list, and up to ten options, each a title and an optional description.
#
# A WhatsApp Cloud or 360dialog inbox gets a real interactive list (an `input_select` message, which
# their providers turn into `type: list` because `button_text` is set). Every other channel either has
# no list at all (Baileys, Z-API, the session providers, e-mail, SMS) or caps its options in its own
# way, so it gets the same menu as numbered text, which reads fine anywhere.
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
    list_supported? ? create_list_message : create_text_message
  end

  private

  def list_supported?
    channel = @conversation.inbox.channel
    channel.is_a?(Channel::Whatsapp) && LIST_PROVIDERS.include?(channel.provider)
  end

  # Built here and not through Messages::MessageBuilder: the builder replaces `content_attributes`
  # with the automation rule id alone, which would drop the items and the button text.
  def create_list_message
    @conversation.messages.create!(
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

  def create_text_message
    params = { content: numbered_text, private: false, content_attributes: { automation_rule_id: @rule.id } }
    Messages::MessageBuilder.new(nil, @conversation, params).perform
  end

  # The title is sent stripped, the form the rule's validation measured and compared for duplicates.
  def list_item(item)
    title = item[:title].strip
    list_item = { title: title, value: title }
    list_item[:description] = item[:description] if item[:description].present?
    list_item
  end

  def numbered_text
    lines = items.each_with_index.map do |item, index|
      line = "#{index + 1}. #{item[:title].strip}"
      item[:description].present? ? "#{line} - #{item[:description]}" : line
    end
    "#{@params[:body]}\n\n#{lines.join("\n")}"
  end

  def items
    Array(@params[:items]).map(&:with_indifferent_access)
  end
end

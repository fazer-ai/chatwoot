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
# The body is the part the rule renders, the options are sent as the admin typed them, on both paths. So
# the numbered text is built from the body already rendered here and made inert to any later render:
# the message renders its content again at create, and an e-mail inbox renders the HTML body once more,
# with no agent at all, which would otherwise change what `{{agent.name}}` says or fill an option in.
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
    return create_text_message(message.content.to_s) unless list_supported? && list_body_fits?(message)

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

  # The rendered body is escaped for Liquid rather than rendered a second time, which would run whatever
  # template syntax a contact's name or attribute carries.
  def create_text_message(rendered_body)
    params = { content: liquid_literal(numbered_text(rendered_body)), private: false, content_attributes: { automation_rule_id: @rule.id } }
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
  def numbered_text(rendered_body)
    lines = items.each_with_index.map do |item, index|
      line = "#{index + 1}#{line_markdown? ? '\\.' : '.'} #{item[:title].strip}"
      item[:description].present? ? "#{line} - #{item[:description]}" : line
    end
    body = rendered_body.strip.present? ? rendered_body : nil
    [body, lines.join(line_markdown? ? "\\\n" : "\n")].compact.join("\n\n")
  end

  # LINE reads the text as Markdown and keeps neither the numbers of an ordered list nor a single line
  # break, so its options would arrive unnumbered, or all on one line. An escaped marker is plain text and a
  # trailing backslash is a hard break, which reach the contact as `1.` on lines of their own.
  def line_markdown?
    @conversation.inbox.channel_type == 'Channel::Line'
  end

  # Text that comes out of a Liquid render exactly as it went in. Every render first wraps each `code`
  # span in a raw block (`modified_liquid_content`), so only what sits outside those spans is escaped.
  def liquid_literal(text)
    text.split(/(`.*?`)/m).each_with_index.map do |part, index|
      index.odd? ? part : part.gsub(/\{\{|\{%/) { |tag| "{{ '#{tag}' }}" }
    end.join
  end

  def items
    Array(@params[:items]).map(&:with_indifferent_access)
  end
end

class AutomationRules::ActionService < ActionService
  def initialize(rule, account, conversation)
    super(conversation)
    @rule = rule
    @account = account
    Current.executed_by = rule
  end

  def perform
    # Nothing a rule does reaches a WhatsApp group's conversation the upgrade keeps in the system inbox,
    # which nobody sees: not only its sends, also a webhook or a transcript of it. A monitor's rule with no
    # condition runs without the condition filter that refuses it (#1142).
    return if group_staging?

    # The activity messages the actions trigger are rendered as each change commits, in the thread's
    # locale. A rule runs in Sidekiq, where that is the locale of whoever enqueued the event (English
    # for an inbound message) or the process default, so the account's is named here. No
    # InvalidLocale guard: `locale` is an enum over LANGUAGES_CONFIG, all of it loaded.
    I18n.with_locale(@account.locale) do
      # Taken once, before the first action: the text of every action of this run reads the same
      # picture, and reads it even after the actions that erase what it shows already ran.
      Current.conversation_snapshot = ConversationSnapshot.new(@conversation)

      @rule.actions.each do |action|
        @conversation.reload
        action = action.with_indifferent_access
        begin
          send(action[:action_name], action[:action_params])
        rescue StandardError => e
          ChatwootExceptionTracker.new(e, account: @account).capture_exception
        end
      end
    end
  ensure
    Current.reset
  end

  private

  def send_attachment(blob_ids)
    return if conversation_a_tweet?

    blobs = @rule.files.blobs.where(id: blob_ids)

    return if blobs.blank?

    params = { content: nil, private: false, attachments: blobs, content_attributes: { automation_rule_id: @rule.id } }
    Messages::MessageBuilder.new(nil, @conversation, params).perform
  end

  # A WhatsApp group's conversation the upgrade still keeps in the system inbox (#1138).
  def group_staging?
    Whatsapp::Groups::SystemInbox.system?(@conversation.inbox)
  end

  def send_webhook_event(webhook_url)
    payload = @conversation.webhook_data.merge(event: "automation_event.#{@rule.event_name}")
    WebhookJob.perform_later(webhook_url[0], payload)
  end

  def send_message(message)
    return if conversation_a_tweet?

    params = { content: message[0], private: false, content_attributes: { automation_rule_id: @rule.id } }
    Messages::MessageBuilder.new(nil, @conversation, params).perform
  end

  def send_interactive_list(params)
    return if conversation_a_tweet?

    AutomationRules::InteractiveListService.new(rule: @rule, conversation: @conversation, params: params[0]).perform
  end

  def send_whatsapp_template(params)
    template = params[0]
    # Templates belong to the inbox they were picked from; the rule may match conversations in other inboxes.
    return unless @conversation.inbox_id == template[:inbox_id]
    # Like campaigns, skip when a value renders blank (e.g. a contact without an email): WhatsApp rejects the template.
    return if blank_template_value?(template[:template_params][:processed_params], template_drops)

    message_params = {
      content: template[:content],
      private: false,
      content_attributes: { automation_rule_id: @rule.id },
      template_params: template[:template_params].merge(content_mode: 'raw_template')
    }
    Messages::MessageBuilder.new(nil, @conversation, message_params).perform
  end

  def blank_template_value?(value, drops)
    case value
    when Hash then value.values.any? { |item| blank_template_value?(item, drops) }
    when Array then value.any? { |item| blank_template_value?(item, drops) }
    when String then value.include?('{{') && Liquid::Template.parse(value).render(drops).blank?
    else false
    end
  end

  # The same variables Liquidable renders the template with when the message is created.
  def template_drops
    {
      'contact' => ContactDrop.new(@conversation.contact),
      'agent' => UserDrop.new(@conversation.assignee),
      'conversation' => ConversationDrop.new(@conversation),
      'inbox' => InboxDrop.new(@conversation.inbox),
      'account' => AccountDrop.new(@account)
    }
  end

  def add_private_note(message)
    return if conversation_a_tweet?

    params = { content: message[0], private: true, content_attributes: { automation_rule_id: @rule.id } }
    Messages::MessageBuilder.new(nil, @conversation.reload, params).perform
  end

  def send_email_to_team(params)
    teams = @account.teams.where(id: params[0][:team_ids])

    teams.each do |team|
      break unless @account.within_email_rate_limit?

      TeamNotifications::AutomationNotificationMailer.with(account: @account)
                                                     .conversation_creation(@conversation, team, params[0][:message])&.deliver_now
      @account.increment_email_sent_count
    end
  end

  def scheduled_message_attachment_blob(blob_id)
    return if blob_id.blank?

    attachment = @rule.files.find { |file| file.blob_id == blob_id.to_i }
    attachment&.blob
  end
end

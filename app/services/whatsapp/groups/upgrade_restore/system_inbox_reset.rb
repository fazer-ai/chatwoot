# Puts an account's system inbox back as this version creates it (Whatsapp::Groups::SystemInbox),
# for an installation that went back to .177.1 after .178 (#1097). That release does not know the
# system inbox and shows it as an ordinary API inbox, where an administrator may have renamed it, set
# it up, added agents or a bot, and agents may have written in its conversations. None of it reached
# WhatsApp, and in this version each of those would reach every group of the account:
#
# - its name, its setup and its working hours go back to the ones it is created with, and the
#   webhook of its API channel goes, which would otherwise be sent the account's group messages.
# - its members go: the system inbox is one of the inboxes a group's conversation is seen through
#   (GroupAudience), so they would see every group of the account.
# - its bot goes, and comes off every conversation it was put on, a conversation waiting on it
#   open for a person, as when an old conversation becomes the group's (Whatsapp::Groups::HistoryMerge).
#   So do the bots that only observed it, the webhooks and integrations (Dialogflow) scoped to it and,
#   on Enterprise, its Captain assistant: each would be sent the account's group messages or
#   resolved group transcripts. A conversation left waiting on any of them is open for a person.
# - an automation rule saved for it on .177.1 would run on every group, a webhook action sending each
#   group's messages: the inbox condition stops naming it, so the part of the rule that needed it
#   no longer matches, and a rule that needed nothing else is turned off, kept for an administrator
#   to read. Rules on other inboxes, and the rest of each rule, are left as they are.
# - no Client API session survives: its contact sessions lose their verification. The Client API
#   does not serve the system inbox, no event is broadcast to its contact sessions and RoomChannel
#   refuses their tokens, so an integration .177.1 let open one there can neither reconnect nor
#   listen. The tokens themselves stay, so a second run changes nothing.
# - a message an agent, an automation or a satisfaction survey sent in it names no number to leave
#   through, and none of them left: each is marked failed, with the reason, as a send this version
#   refuses is.
#
# Written past the model callbacks, as the setup and the history it restores rather than anyone's
# action: no automation, webhook or send fires for it. Leaves nothing for a second run to change.
class Whatsapp::Groups::UpgradeRestore::SystemInboxReset
  SystemInbox = Whatsapp::Groups::SystemInbox
  # What says which inbox it is, rather than how it is set up.
  IDENTITY = %w[id account_id channel_id channel_type whatsapp_groups_system created_at updated_at].freeze
  REASON = 'errors.whatsapp.written_in_groups_archive'.freeze
  # An inbox id no inbox has. Not 0: the dashboard's rule editor reads a 0 as no id and would save the
  # condition as an object the query cannot bind, failing the whole rule (filterQueryGenerator).
  NO_INBOX = -1

  def initialize(inbox)
    @inbox = inbox
  end

  def perform
    Inbox.transaction do
      reset_setup
      InboxMember.where(inbox_id: @inbox.id).delete_all
      AgentBotInbox.where(inbox_id: @inbox.id).delete_all
      AgentBotObserver.where(inbox_id: @inbox.id).delete_all
      CaptainInbox.where(inbox_id: @inbox.id).delete_all if defined?(CaptainInbox)
      Webhook.where(inbox_id: @inbox.id).delete_all
      Integrations::Hook.where(inbox_id: @inbox.id).delete_all
      revoke_client_sessions
      retire_automation_rules
      release_bot
      mark_unsent
    end
  end

  private

  # rubocop:disable Rails/SkipsModelValidations
  # Every column as SystemInbox.create leaves it: its own values over the columns' defaults.
  def reset_setup
    setup = Inbox.column_defaults.except(*IDENTITY).merge('name' => SystemInbox::NAME).merge(SystemInbox::SETTINGS.stringify_keys)
    changed = setup.reject { |column, value| @inbox[column] == value }
    @inbox.update_columns(changed) if changed.any?
    WorkingHour.where(inbox_id: @inbox.id).delete_all
    InboxAssignmentPolicy.where(inbox_id: @inbox.id).delete_all
    channel = @inbox.channel
    channel.update_columns(webhook_url: nil) if channel.try(:webhook_url).present?
  end

  def release_bot
    Conversation.where(inbox_id: @inbox.id, status: :pending).update_all(status: Conversation.statuses[:open])
    Conversation.where(inbox_id: @inbox.id).where('assignee_agent_bot_id IS NOT NULL OR ai_assignee_type IS NOT NULL')
                .update_all(assignee_agent_bot_id: nil, ai_assignee_type: nil)
  end

  # The conditions keep their order and operators, which AutomationRules::ConditionsFilterService reads
  # in two halves (the query, and the conditions on a change apart): only the archive leaves them. One
  # that named it among other inboxes keeps the others. One that named it alone names NO_INBOX, which
  # no conversation is in, so its branch can no longer match and the other branches run as they did.
  # A rule with nothing but such conditions is turned off instead.
  def retire_automation_rules
    AutomationRule.where(account_id: @inbox.account_id).find_each do |rule|
      conditions = Array(rule.conditions)
      next if conditions.none? { |condition| names_inbox?(condition) }

      if conditions.all? { |condition| names_alone?(condition) }
        rule.update_columns(active: false) if rule.active?
      else
        rule.update_columns(conditions: conditions.map { |condition| without_inbox(condition) })
      end
    end
  end

  # A built-in inbox condition: an account attribute called inbox_id says so in custom_attribute_type.
  def names_inbox?(condition)
    condition['attribute_key'] == 'inbox_id' && condition['filter_operator'] == 'equal_to' && condition['custom_attribute_type'].blank? &&
      Array(condition['values']).map(&:to_s).include?(@inbox.id.to_s)
  end

  def names_alone?(condition)
    names_inbox?(condition) && (Array(condition['values']).map(&:to_s) - [@inbox.id.to_s]).empty?
  end

  def without_inbox(condition)
    return condition unless names_inbox?(condition)

    others = Array(condition['values']).reject { |value| value.to_s == @inbox.id.to_s }
    condition.merge('values' => others.presence || [NO_INBOX])
  end

  def revoke_client_sessions
    ContactInbox.where(inbox_id: @inbox.id, hmac_verified: true).update_all(hmac_verified: false)
  end

  # A message with a WhatsApp id reached WhatsApp, however it got there: only the others.
  def mark_unsent
    reason = I18n.with_locale(locale) { I18n.t(REASON) }
    Message.where(inbox_id: @inbox.id, message_type: [:outgoing, :template], private: false, sent_via_inbox_id: nil, source_id: [nil, ''])
           .where.not(status: :failed).find_each do |message|
      message.update_columns(status: Message.statuses[:failed], content_attributes: message.content_attributes.to_h.merge('external_error' => reason))
    end
  end
  # rubocop:enable Rails/SkipsModelValidations

  def locale
    locale = @inbox.account.locale.to_s
    I18n.available_locales.map(&:to_s).include?(locale) ? locale : I18n.default_locale
  end
end

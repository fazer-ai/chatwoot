# The inbox a person is shown for a conversation (#1091). A conversation's own inbox, but for a
# WhatsApp group's conversation, which is kept in the account's hidden system inbox
# (Whatsapp::Groups::SystemInbox), the real inboxes the group is seen through that the person sees
# (Conversations::AudienceNarrowing): the system inbox is an internal storage detail and is never
# named to anyone. Their names are joined, one name when there is one.
#
# Stands in for the inbox where text is written for a person (a push title, an email, a search
# result): `name`, `sanitized_name`, `channel_type` and `id` are those of the shown inboxes, and a
# group off everywhere, which only administrators see, has none.
class Conversations::ShownInbox
  attr_reader :inboxes

  # The conversation's own inbox when it is a real one, else a ShownInbox for `user` (every
  # inbox the group is seen through when nobody in particular reads it).
  def self.for(conversation, user = nil)
    inbox = conversation&.inbox
    return inbox unless inbox&.whatsapp_groups_system?

    new(conversation, user)
  end

  # The inbox a message goes out on, for text rendered into it: a group message sits in the hidden inbox and goes
  # out on the number in sent_via_inbox. A message sent on no number (a private note) names no inbox, since its
  # readers may each see the group through a different one.
  # Takes a Message or a ScheduledMessage.
  def self.sending(message)
    inbox = message.inbox
    return inbox unless inbox&.whatsapp_groups_system?

    id = message.sent_via_inbox_id
    id && Inbox.find_by(id: id, account_id: message.account_id, whatsapp_groups_system: false)
  end

  # How a conversation's inbox is named where the reader is not one agent who sees it (a customer, a transcript
  # recipient, a team): a group, kept in the system inbox, is named after the account, never after an inbox.
  def self.for_everyone(conversation)
    inbox = conversation&.inbox
    return inbox unless inbox&.whatsapp_groups_system?

    AccountNamed.new(conversation.account)
  end

  # The inboxes a group is seen through as handed to a client: never the system inbox it is kept in.
  def self.audience_ids(conversation, ids)
    conversation.inbox&.whatsapp_groups_system? ? ids - [conversation.inbox_id] : ids
  end

  # How an inbox is named in data that leaves for an integration (account webhooks, agent bots, Slack, a CRM),
  # which people read in another system without Chatwoot's per-inbox permissions (#1100). A group, kept in the
  # system inbox, is named after the real inbox one of its messages went out on (sent_via_inbox) or came in through
  # (the inbox that delivered it), and otherwise after the account: listing every inbox the group is on would tell
  # those readers about inboxes they may not see. The id is left alone: integrations route by it.
  def self.integration_name(inbox, message: nil)
    return inbox&.name unless inbox&.whatsapp_groups_system?

    message_inbox(message)&.name || inbox.account.name
  end

  def self.message_inbox(message)
    return if message.nil?
    return Whatsapp::Groups::Admission.named_media_inbox(message) if message.incoming?

    sending(message)
  end
  private_class_method :message_inbox

  # The inbox's webhook_data with that name.
  def self.webhook_data(inbox, message: nil)
    data = inbox.webhook_data
    return data unless inbox&.whatsapp_groups_system?

    data.merge(name: integration_name(inbox, message: message))
  end

  # The channel a group is shown as in an integration: WhatsApp, not the system inbox's API channel.
  def self.integration_channel(inbox, channel_name)
    inbox&.whatsapp_groups_system? ? 'WhatsApp' : channel_name
  end

  def self.system?(inbox) = inbox.respond_to?(:whatsapp_groups_system?) && inbox.whatsapp_groups_system?

  def initialize(conversation, user = nil)
    ids = user ? Conversations::AudienceNarrowing.ids_for(conversation, user) : conversation.audience_inbox_ids
    @inboxes = Inbox.where(id: ids, account_id: conversation.account_id, whatsapp_groups_system: false).order(:id).to_a
  end

  def id = inboxes.first&.id
  def channel_type = inboxes.first&.channel_type
  def name = inboxes.map(&:name).join(', ')
  def sanitized_name = inboxes.map(&:sanitized_name).join(', ')
  def whatsapp_groups_system? = false
  def to_drop = InboxDrop.new(self)
end

# WhatsApp group replicas (#1127, checkpoint 1, #1128), behind an account switch that is off by
# default (`settings.whatsapp_group_replicas`).
#
# With the switch on, a group turned on in a real inbox is filed in that inbox's replica: a normal
# conversation of the inbox (`inbox_id` is the inbox, `contact_inbox` is the inbox's membership row
# in the group), carrying everything the inbox configures for its conversations. Each inbox files
# only what its own number receives, so there is no group-wide lock and no system inbox. A
# message the group sent is a thin row in every replica that received it, and its content,
# attributes and file live once in a GroupMessageContent.
#
# The switch is read per group: a group already kept in the account's system inbox
# (Whatsapp::Groups::SystemInbox) stays there whatever the switch says, until the migration of a
# later checkpoint moves it. Turning the switch off sends the groups filed in replicas back to the
# system inbox for what arrives from then on (Whatsapp::Groups::ReplicasOffJob), and they keep
# filing in their replicas until it has.
module Whatsapp::Groups::Replicas
  SETTING = 'whatsapp_group_replicas'.freeze
  # Stamped on a replica's row for a message another of the account's numbers wrote into the group:
  # the inbox of that number. Such a row is shown, and counts as the group's activity, but it is not
  # a customer's message: it wakes no bot and no automation, reopens nothing and leaves the reply
  # wait alone, so two inboxes' bots in the same group never answer each other.
  ACCOUNT_AUTHOR = 'account_author_inbox_id'.freeze

  module_function

  def enabled?(account)
    account.present? && account.settings.to_h[SETTING] == true && Whatsapp::Session::Registry.groups_enabled?
  end

  MEMO = :@whatsapp_replica_group

  # Whether this group files in replicas: it is not kept in the system inbox, and either the switch
  # is on or the group already files in replicas here. The second half is the switch going off:
  # the group keeps filing in its replicas until Whatsapp::Groups::ReplicasOffJob gives it its
  # system-inbox row, so nothing that arrives in between is dropped.
  #
  # Whether the group has a system-inbox row is memoized on the contact, since a list asks it per
  # row, and forgotten when the row is created (Whatsapp::Groups::SystemInbox.row_for!) or the
  # contact reloaded. The switch is read every time.
  def group?(group_contact)
    return false unless group_contact&.group_type_group? && Whatsapp::Session::Registry.groups_enabled?
    return false unless without_system_row?(group_contact)

    enabled?(group_contact.account) || ContactInbox.exists?(contact_id: group_contact.id, group_enabled: true)
  end

  def without_system_row?(group_contact)
    return group_contact.instance_variable_get(MEMO) if group_contact.instance_variable_defined?(MEMO)

    group_contact.instance_variable_set(MEMO, Whatsapp::Groups::SystemInbox.row_for(group_contact).nil?)
  end

  def forget(group_contact)
    group_contact.remove_instance_variable(MEMO) if group_contact&.instance_variable_defined?(MEMO)
  end

  # A group's replica: its conversation in a real WhatsApp inbox, while the group files in replicas.
  def conversation?(conversation)
    return false if conversation.nil? || !conversation.group_type_group?

    inbox = conversation.inbox
    inbox&.channel.is_a?(Channel::Whatsapp) && !Whatsapp::Groups::SystemInbox.system?(inbox) && group?(conversation.contact)
  end

  # Whether the replica can be answered: its inbox's number is still in the group, the group is on
  # there and the provider takes part in groups.
  def reply_open?(conversation)
    row = conversation.contact_inbox
    row.present? && row.contact_id == conversation.contact_id && !row.group_left? && row.group_enabled? &&
      Whatsapp::Groups::Admission.handles_groups?(conversation.inbox)
  end

  def account_echo?(message)
    message.incoming? && message.content_attributes.to_h[ACCOUNT_AUTHOR].present?
  end

  # The same group's replicas in the account's other inboxes that the person (`user_context`, the
  # policy context) may open: the latest conversation of each other inbox, the oldest inbox first.
  def siblings(conversation, user_context)
    return [] unless conversation?(conversation)

    ids = Conversation.group_replicas.where(account_id: conversation.account_id, contact_id: conversation.contact_id)
                      .where.not(inbox_id: conversation.inbox_id).group(:inbox_id).maximum(:id).values
    Conversation.where(id: ids).includes(:inbox).order(:inbox_id).select do |sibling|
      Whatsapp::Groups::SystemInbox.system?(sibling.inbox) ? false : ConversationPolicy.new(user_context, sibling).show?
    end
  end
end

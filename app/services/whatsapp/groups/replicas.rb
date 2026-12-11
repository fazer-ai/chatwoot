# WhatsApp group replicas (#1127): a group turned on in a real inbox is filed in that inbox's replica,
# a normal conversation of the inbox (`inbox_id` is the inbox, `contact_inbox` is the inbox's membership
# row in the group), carrying everything the inbox configures for its conversations. Each inbox files
# only what its own number receives, so there is no group-wide lock. A message the group sent is a thin
# row in every replica that received it, and its text and file live once in a GroupMessageContent.
#
# Since checkpoint 3 (#1134) this is how every account files its groups. The groups the system inbox
# (Whatsapp::Groups::SystemInbox) held were moved to replicas by Whatsapp::Groups::ReplicaMigration,
# which leaves their system conversation untouched for a rollback and records the move
# (WhatsappGroupReplicaMigration). Two kinds of group still file in the system inbox: one whose move
# failed, which stays there until a rerun moves it, and a legacy group still waiting for the upgrade's
# restore (Whatsapp::Groups::UpgradeRestore), which merges the history the real inboxes held into the
# system inbox first.
module Whatsapp::Groups::Replicas
  # An internal rollout flag, not an operator setting: no screen or API sets it. An account with it
  # explicitly false files groups turned on from then on in the system inbox, which only the specs of
  # that path still use. It goes with the system inbox in checkpoint 4.
  SETTING = 'whatsapp_group_replicas'.freeze
  # Stamped on a replica's row for a message another of the account's numbers wrote into the group:
  # the inbox of that number. Such a row is shown, and counts as the group's activity, but it is not
  # a customer's message: it wakes no bot and no automation, reopens nothing and leaves the reply
  # wait alone, so two inboxes' bots in the same group never answer each other.
  ACCOUNT_AUTHOR = 'account_author_inbox_id'.freeze

  module_function

  def enabled?(account)
    account.present? && account.settings.to_h[SETTING] != false && Whatsapp::Session::Registry.groups_enabled?
  end

  MEMO = :@whatsapp_replica_group

  # Whether this group files in replicas. A group moved by the migration always does. One the system
  # inbox still holds does not, nor does a legacy group waiting for its restore. Any other does, and
  # also, with the rollout flag off, one that already has a replica.
  #
  # Where the group stands is memoized on the contact, since a list asks it per row, and forgotten
  # when its system-inbox row is created (Whatsapp::Groups::SystemInbox.row_for!), when it is moved, or
  # when the contact is reloaded. The flag is read every time.
  def group?(group_contact)
    return false unless group_contact&.group_type_group? && Whatsapp::Session::Registry.groups_enabled?

    return false unless enabled?(group_contact.account) || Conversation.group_replicas.exists?(contact_id: group_contact.id) ||
                        moved?(group_contact)

    %i[system awaiting_restore].exclude?(standing(group_contact))
  end

  # :moved, :system (held by the system inbox), :awaiting_restore or :free.
  def standing(group_contact)
    return group_contact.instance_variable_get(MEMO) if group_contact.instance_variable_defined?(MEMO)

    group_contact.instance_variable_set(MEMO, read_standing(group_contact))
  end

  def read_standing(group_contact)
    if Whatsapp::Groups::SystemInbox.row_for(group_contact)
      moved?(group_contact) ? :moved : :system
    elsif awaiting_restore?(group_contact)
      :awaiting_restore
    else
      :free
    end
  end

  def moved?(group_contact)
    WhatsappGroupReplicaMigration.ready? && WhatsappGroupReplicaMigration.exists?(group_contact_id: group_contact.id)
  end

  # A group conversation a real WhatsApp inbox kept before groups moved to the system inbox (#1050),
  # holding more than private notes, with no row in the system inbox yet: the restore has not run for
  # it. A replica is never one (ConversationGroupReplica marks it). The notes the restore leaves where
  # the group is off do not count, so a group restored with only those left behind is not waiting.
  def awaiting_restore?(group_contact)
    Conversation.group_type_group.where(contact_id: group_contact.id)
                .where(inbox_id: Inbox.where(channel_type: 'Channel::Whatsapp', whatsapp_groups_system: false).select(:id))
                .where.not(id: Conversation.group_replicas.where(contact_id: group_contact.id).select(:id))
                .where('EXISTS (SELECT 1 FROM messages WHERE messages.conversation_id = conversations.id AND messages.private = FALSE)')
                .exists?
  end

  def forget(group_contact)
    group_contact.remove_instance_variable(MEMO) if group_contact&.instance_variable_defined?(MEMO)
  end

  # The group's conversation in the system inbox after the group moved to replicas: kept for a
  # rollback, seen by nobody and answered by nobody.
  def retired_thread?(conversation)
    conversation.present? && conversation.group_type_group? && Whatsapp::Groups::SystemInbox.system?(conversation.inbox) &&
      conversation.contact.present? && moved?(conversation.contact)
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

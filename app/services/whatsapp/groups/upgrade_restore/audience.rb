# Who saw a WhatsApp group's conversation in the system inbox under v3 (#1050): the administrators, and
# the members of every real inbox the group is on in whose number is still in the group and whose
# provider handles groups. Since checkpoint 4 (#1138) nobody sees a system conversation, so this is
# no longer a permission: only the upgrade asks it (Whatsapp::Groups::UpgradeRestore,
# Whatsapp::Groups::HistoryMerge, Whatsapp::Groups::ReplicaMigration), for a group the system inbox
# still holds, to decide which assignee and participants the group keeps until it moves to its
# replicas, and where those replicas go. Frozen with the rest of the upgrade.
module Whatsapp::Groups::UpgradeRestore::Audience
  module_function

  def system_inbox_ids = Inbox.where(whatsapp_groups_system: true).select(:id)

  # The rows a group is seen through: on, the number still in the group, and a provider that
  # handles groups (an inbox converted to another provider keeps its rows and stops counting).
  def visible_rows
    ContactInbox.group_enabled.where(group_left_at: nil)
                .where(inbox_id: Inbox.where(channel_type: 'Channel::Whatsapp',
                                             channel_id: Channel::Whatsapp.where(provider: group_providers).select(:id)).select(:id))
  end

  # The WhatsApp providers that take part in groups (Whatsapp::Groups::Admission.handles_groups?).
  def group_providers
    Whatsapp::Session::Registry.descriptors.map(&:key).select do |provider|
      Whatsapp::Groups::Admission.handles_groups?(Inbox.new(channel: Channel::Whatsapp.new(provider: provider)))
    end
  end

  # A conversation in the system inbox, which a group's audience applies to. Any other conversation
  # is its own inbox's.
  def applies?(conversation)
    conversation.group_type_group? && conversation.contact_id.present? && Whatsapp::Groups::SystemInbox.system?(conversation.inbox)
  end

  def inbox_ids(conversation)
    return [conversation.inbox_id] unless applies?(conversation)

    [conversation.inbox_id] | visible_rows.where(contact_id: conversation.contact_id).pluck(:inbox_id)
  end

  # Who it can be assigned to or joined by: the agents of the inboxes it is seen through, and the
  # administrators, as an ordinary conversation and its inbox (Inbox#assignable_agents).
  def assignable_agents(conversation)
    return conversation.inbox.assignable_agents unless applies?(conversation)

    members = User.where(id: InboxMember.where(inbox_id: inbox_ids(conversation)).select(:user_id))
    (conversation.account.users.where(id: members.select(:id)) + conversation.account.administrators).uniq
  end

  # Whether `user` saw the conversation: an administrator, or a member of an inbox it is seen through.
  # Never through a team: v3 kept a group's conversation out of every team's reach.
  def sees?(user, conversation)
    return false if user.nil?

    account_user = AccountUser.find_by(account_id: conversation.account_id, user_id: user.id)
    return false if account_user.nil?
    return true if account_user.administrator?

    user.inboxes.where(account_id: conversation.account_id).exists?(id: inbox_ids(conversation))
  end
end

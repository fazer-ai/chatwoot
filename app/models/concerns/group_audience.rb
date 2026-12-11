# Who can see a conversation, said in one place. A conversation is seen through its own inbox, and
# a WhatsApp group's conversation, kept in the account's hidden system inbox
# (Whatsapp::Groups::SystemInbox), through every real inbox the group is on in whose number is still
# in the group and whose provider handles groups: one conversation per group in the account,
# visible to anyone who accesses any of them. Everything that decides who sees a conversation goes
# through here: the permission filter (lists, filters, counts, search), the conversation policy
# (opening it, the API), the cable broadcasts and the notifications.
#
# The system inbox has no members, so a group that is off everywhere is seen by administrators
# only, who see every conversation. With groups switched off for the installation only the
# conversation's own inbox counts, as before groups existed.
module GroupAudience
  extend ActiveSupport::Concern

  included do
    # The conversations seen through any of these inboxes. Only a group's own thread: a group
    # contact can also have an ordinary conversation (an API inbox's), seen through its inbox only.
    scope :through_inboxes, lambda { |inbox_ids|
      next where(inbox_id: inbox_ids) unless GroupAudience.groups_enabled?

      where(inbox_id: inbox_ids).or(group_threads_on(inbox_ids))
    }

    # The group threads of the groups that are on in any of these inboxes: only the one kept in the
    # system inbox. A conversation of the group contact anywhere else is its own inbox's.
    scope :group_threads_on, lambda { |inbox_ids|
      group_type_group.where(inbox_id: GroupAudience.system_inbox_ids, contact_id: GroupAudience.group_contacts_on(inbox_ids))
                      .where.not(contact_id: WhatsappGroupReplicaMigration.group_ids)
    }

    # The system conversations of groups moved to replicas (#1134), kept for a rollback and seen by
    # nobody, administrators included.
    scope :retired_group_threads, lambda {
      group_type_group.where(inbox_id: GroupAudience.system_inbox_ids, contact_id: WhatsappGroupReplicaMigration.group_ids)
    }
    scope :without_retired_group_threads, lambda {
      next all unless WhatsappGroupReplicaMigration.ready?

      where.not(id: Conversation.unscoped.retired_group_threads.select(:id))
    }

    # What a team reaches: never a group's conversation in the system inbox, which is seen through the
    # inboxes the group is on in and, off everywhere, by administrators only.
    scope :reached_by_teams, ->(team_ids) { where(team_id: team_ids).where.not(inbox_id: GroupAudience.system_inbox_ids) }
  end

  def self.system_inbox_ids = Inbox.where(whatsapp_groups_system: true).select(:id)

  # The same rule as a SQL fragment, for a query that builds its own conditions
  # (Conversations::PermissionFilterService's planner hint). `inbox_ids_sql` selects inbox ids.
  def self.sql_through(inbox_ids_sql)
    own = "(conversations.inbox_id + 0) IN (#{inbox_ids_sql})"
    return own unless groups_enabled?

    group_rows = visible_rows.where("contact_inboxes.inbox_id IN (#{inbox_ids_sql})").select(:contact_id).to_sql
    group_thread = "conversations.group_type = #{Conversation.group_types[:group]} AND " \
                   "conversations.inbox_id IN (#{system_inbox_ids.to_sql})"
    group_thread += " AND conversations.contact_id NOT IN (#{WhatsappGroupReplicaMigration.group_ids.to_sql})" if WhatsappGroupReplicaMigration.ready?
    "(#{own} OR (#{group_thread} AND conversations.contact_id IN (#{group_rows})))"
  end

  # The group contacts that are on in any of these inboxes.
  def self.group_contacts_on(inbox_ids)
    visible_rows.where(inbox_id: inbox_ids).select(:contact_id)
  end

  # The rows a group is seen through: on, the number still in the group, and a provider that
  # handles groups (an inbox converted to another provider keeps its rows and stops counting).
  def self.visible_rows
    ContactInbox.group_enabled.where(group_left_at: nil)
                .where(inbox_id: Inbox.where(channel_type: 'Channel::Whatsapp',
                                             channel_id: Channel::Whatsapp.where(provider: group_providers).select(:id)).select(:id))
  end

  # The WhatsApp providers that take part in groups (Whatsapp::Groups::Admission.handles_groups?).
  def self.group_providers
    Whatsapp::Session::Registry.descriptors.map(&:key).select do |provider|
      Whatsapp::Groups::Admission.handles_groups?(Inbox.new(channel: Channel::Whatsapp.new(provider: provider)))
    end
  end

  def self.groups_enabled?
    Whatsapp::Session::Registry.groups_enabled?
  end

  # The inboxes this conversation is seen through: its own, which for a group is the system inbox
  # and has no members, and the real inboxes the group is on in.
  def audience_inbox_ids
    return [inbox_id] unless group_audience?

    [inbox_id] | GroupAudience.visible_rows.where(contact_id: contact_id).pluck(:inbox_id)
  end

  # Every inbox whose number is in the group, the group on there or not: where a change of who
  # sees it has to be undone too (Conversations::UnreadCounts::Refresher).
  def group_member_inbox_ids
    return [inbox_id] unless group_audience?

    [inbox_id] | ContactInbox.where(contact_id: contact_id).pluck(:inbox_id)
  end

  # A group's conversation kept in the system inbox, with groups on. A conversation of the group
  # contact in any other inbox is seen through that inbox only.
  def group_audience?
    group_type_group? && contact_id.present? && GroupAudience.groups_enabled? && Whatsapp::Groups::SystemInbox.system?(inbox)
  end

  # A WhatsApp group's conversation once no number keeps the group (off everywhere, or every number
  # it is on through gone from it): it stays where it is, seen by administrators only, with a
  # notice in place of the composer, and the group's messages are not kept until it is turned on
  # again (Whatsapp::Groups::Admission.kept?).
  def group_disabled?
    group_audience? && Whatsapp::Groups::SystemInbox.system?(inbox) && !Whatsapp::Groups::Admission.kept?(contact)
  end

  # Who it can be assigned to or joined by: the agents of the inboxes it is seen through, and the
  # administrators, as an ordinary conversation and its inbox (Inbox#assignable_agents).
  def assignable_agents
    return inbox.assignable_agents unless group_audience?

    (account.users.where(id: audience_members.select(:id)) + account.administrators).uniq
  end

  # The agents of the real inboxes it is seen through. An administrator who is a member of none of
  # them is not here, as with an ordinary conversation and its inbox's members.
  def audience_members
    ids = audience_inbox_ids
    return inbox.members if ids == [inbox_id]

    User.where(id: InboxMember.where(inbox_id: ids).select(:user_id))
  end
end

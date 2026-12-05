# Who can see a conversation, said in one place. A conversation is seen through its own inbox,
# and a WhatsApp group's conversation also through every inbox the group is on in
# (ContactInbox#group_enabled?): one conversation per group in the account, visible to anyone who
# accesses any of them. Everything that decides who sees a conversation goes through here: the
# permission filter (lists, filters, counts, search), the conversation policy (opening it, the
# API), the cable broadcasts and the notifications.
#
# The conversation's own inbox always counts, so a group turned off everywhere stays visible to
# whoever accesses the inbox it was kept in. With groups switched off for the installation only
# the conversation's own inbox counts, as before groups existed.
module GroupAudience
  extend ActiveSupport::Concern

  included do
    # The conversations seen through any of these inboxes. Only a group's own thread: a group
    # contact can also have an ordinary conversation (an API inbox's), seen through its inbox only.
    scope :through_inboxes, lambda { |inbox_ids|
      next where(inbox_id: inbox_ids) unless GroupAudience.groups_enabled?

      where(inbox_id: inbox_ids).or(group_threads_on(inbox_ids))
    }

    # The group threads of the groups that are on in any of these inboxes.
    scope :group_threads_on, ->(inbox_ids) { group_type_group.where(contact_id: GroupAudience.group_contacts_on(inbox_ids)) }
  end

  # The same rule as a SQL fragment, for a query that builds its own conditions
  # (Conversations::PermissionFilterService's planner hint). `inbox_ids_sql` selects inbox ids.
  def self.sql_through(inbox_ids_sql)
    own = "(conversations.inbox_id + 0) IN (#{inbox_ids_sql})"
    return own unless groups_enabled?

    group_rows = ContactInbox.group_enabled.where("contact_inboxes.inbox_id IN (#{inbox_ids_sql})").select(:contact_id).to_sql
    group_thread = "conversations.group_type = #{Conversation.group_types[:group]}"
    "(#{own} OR (#{group_thread} AND conversations.contact_id IN (#{group_rows})))"
  end

  # The group contacts that are on in any of these inboxes.
  def self.group_contacts_on(inbox_ids)
    ContactInbox.group_enabled.where(inbox_id: inbox_ids).select(:contact_id)
  end

  def self.groups_enabled?
    Whatsapp::Session::Registry.groups_enabled?
  end

  # The inboxes this conversation is seen through.
  def audience_inbox_ids
    return [inbox_id] unless group_audience?

    [inbox_id] | ContactInbox.group_enabled.where(contact_id: contact_id).pluck(:inbox_id)
  end

  # Every inbox whose number is in the group, the group on there or not: where a change of who
  # sees it has to be undone too (Conversations::UnreadCounts::Refresher).
  def group_member_inbox_ids
    return [inbox_id] unless group_audience?

    [inbox_id] | ContactInbox.where(contact_id: contact_id).pluck(:inbox_id)
  end

  def group_audience?
    group_type_group? && contact_id.present? && GroupAudience.groups_enabled?
  end

  # A WhatsApp group's conversation once the group is off in every inbox: it stays where it was
  # kept, with a notice in place of the composer, and the group's messages are not kept until it
  # is turned on again (Whatsapp::Groups::Disable). A conversation always lives in the inbox the
  # group is on in when it is on anywhere, so its own membership answers.
  def group_disabled?
    group_type_group? && GroupAudience.groups_enabled? && contact_inbox.present? && !contact_inbox.group_enabled?
  end

  # The agents of those inboxes. An administrator who is a member of none of them is not here,
  # as with an ordinary conversation and its inbox's members.
  def audience_members
    ids = audience_inbox_ids
    return inbox.members if ids == [inbox_id]

    User.where(id: InboxMember.where(inbox_id: ids).select(:user_id))
  end
end

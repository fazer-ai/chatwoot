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
    # The conversations seen through any of these inboxes.
    scope :through_inboxes, lambda { |inbox_ids|
      next where(inbox_id: inbox_ids) unless GroupAudience.groups_enabled?

      where(inbox_id: inbox_ids).or(where(contact_id: GroupAudience.group_contacts_on(inbox_ids)))
    }
  end

  # The same rule as a SQL fragment, for a query that builds its own conditions
  # (Conversations::PermissionFilterService's planner hint). `inbox_ids_sql` selects inbox ids.
  def self.sql_through(inbox_ids_sql)
    own = "(conversations.inbox_id + 0) IN (#{inbox_ids_sql})"
    return own unless groups_enabled?

    group_rows = ContactInbox.group_enabled.where("contact_inboxes.inbox_id IN (#{inbox_ids_sql})").select(:contact_id).to_sql
    "(#{own} OR conversations.contact_id IN (#{group_rows}))"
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
    return [inbox_id] unless GroupAudience.groups_enabled? && contact_id.present?

    [inbox_id] | ContactInbox.group_enabled.where(contact_id: contact_id).pluck(:inbox_id)
  end

  # The agents of those inboxes. An administrator who is a member of none of them is not here,
  # as with an ordinary conversation and its inbox's members.
  def audience_members
    ids = audience_inbox_ids
    return inbox.members if ids == [inbox_id]

    User.where(id: InboxMember.where(inbox_id: ids).select(:user_id))
  end
end

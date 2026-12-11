class Conversations::PermissionFilterService
  attr_reader :conversations, :user, :account

  def initialize(conversations, user, account, plan_hint_selective_filter: false)
    @conversations = conversations
    @user = user
    @account = account
    @plan_hint_selective_filter = plan_hint_selective_filter
  end

  def perform
    # A group moved to replicas keeps its system conversation for a rollback only (#1134).
    return conversations.without_retired_group_threads if user_role == 'administrator'

    accessible_conversations
  end

  private

  def accessible_conversations
    return hinted_accessible_conversations if @plan_hint_selective_filter

    # GroupAudience: the conversation's own inbox, and for a WhatsApp group every inbox it is on in.
    conversations.through_inboxes(user.inboxes.where(account_id: account.id).select(:id))
  end

  # Same rows as accessible_conversations. `inbox_id + 0` keeps the planner from
  # driving the query through an inbox scan, which it grossly misestimates when a
  # highly selective filter (e.g. labels) is present on large accounts (CW-7787).
  def hinted_accessible_conversations
    inbox_ids_sql = 'SELECT inbox_members.inbox_id FROM inbox_members
        INNER JOIN inboxes ON inboxes.id = inbox_members.inbox_id
        WHERE inbox_members.user_id = :user_id AND inboxes.account_id = :account_id'
    conversations.where(GroupAudience.sql_through(inbox_ids_sql), user_id: user.id, account_id: account.id)
  end

  def account_user
    AccountUser.find_by(account_id: account.id, user_id: user.id)
  end

  def user_role
    account_user&.role
  end
end

Conversations::PermissionFilterService.prepend_mod_with('Conversations::PermissionFilterService')

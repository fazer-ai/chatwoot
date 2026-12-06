# Which of a WhatsApp group's inboxes each person is told its conversation is seen through (#1064).
# A group's conversation carries `audience_inbox_ids` (GroupAudience#audience_inbox_ids) so the
# dashboard can file it under every inbox it is seen through, but which of the account's numbers are
# in a group is not for an agent who has no access to them, the same as the send-as picker's list
# (Api::V1::Accounts::Contacts::GroupInboxesController#index). Each person is told the
# conversation's own inbox and those of the others they see: all of them for an administrator,
# the inboxes they are a member of for an agent, none for anyone else.
#
# Narrowed where the payload leaves for one person: the conversation partial for the requester,
# and ActionCableBroadcastJob for each pubsub token, since one broadcast reaches agents who see the
# group through different inboxes.
class Conversations::AudienceNarrowing
  KEY = :audience_inbox_ids

  def self.ids_for(conversation, user)
    ids = conversation.audience_inbox_ids
    account_user = user.is_a?(User) ? user.account_users.find_by(account_id: conversation.account_id) : nil
    return ids if account_user&.administrator?

    seen = account_user ? user.inbox_members.where(inbox_id: ids).pluck(:inbox_id) : []
    ids & ([conversation.inbox_id] | seen)
  end

  def initialize(account_id:, tokens:)
    @account_id = account_id
    @tokens = tokens
  end

  # What `token` receives: `data` with the audience of the conversation in it narrowed to what its
  # person sees, or `data` itself when it carries none.
  def data_for(token, data)
    conversation = audience_holder(data)
    return data if conversation.nil?

    narrowed = conversation.merge(KEY => narrow(conversation, token))
    conversation.equal?(data) ? narrowed : data.merge(nested_key(data) => narrowed)
  end

  private

  # The conversation payload that carries an audience: the event's own (a conversation event) or
  # the one nested under `conversation` (a typing event, which also names who types).
  def audience_holder(data)
    return data if audience?(data)

    nested = data[nested_key(data)] if nested_key(data)
    nested if nested.is_a?(Hash) && audience?(nested)
  end

  def audience?(hash) = hash.key?(KEY) || hash.key?(KEY.to_s)

  def nested_key(data) = [:conversation, 'conversation'].find { |key| data.key?(key) }

  def narrow(conversation, token)
    ids = conversation[KEY] || conversation[KEY.to_s] || []
    own = conversation[:inbox_id] || conversation['inbox_id']
    seen = visible[token]
    return ids if seen == :all

    ids.select { |id| id == own || seen.to_a.include?(id) }
  end

  # Per token, :all for an administrator of the account, the inboxes of the account the person is
  # a member of for an agent, and nothing for a token of no person in the account.
  def visible
    @visible ||= begin
      users = User.where(pubsub_token: @tokens).pluck(:pubsub_token, :id).to_h
      roles = AccountUser.where(account_id: @account_id, user_id: users.values).pluck(:user_id, :role).to_h
      memberships = memberships_of(users.values)
      users.select { |_token, user_id| roles.key?(user_id) }.transform_values do |user_id|
        roles[user_id] == 'administrator' ? :all : memberships.fetch(user_id, [])
      end
    end
  end

  def memberships_of(user_ids)
    InboxMember.joins(:inbox).where(user_id: user_ids, inboxes: { account_id: @account_id })
               .pluck(:user_id, :inbox_id).group_by(&:first).transform_values { |rows| rows.map(&:last) }
  end
end

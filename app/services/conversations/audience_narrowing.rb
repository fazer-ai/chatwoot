# Which of a WhatsApp group's inboxes each person is told its conversation is seen through (#1064).
# A group's conversation carries `audience_inbox_ids` (GroupAudience#audience_inbox_ids) so the
# dashboard can file it under every inbox it is seen through, but which of the account's numbers are
# in a group is not for an agent who has no access to them, the same as the send-as picker's list
# (Api::V1::Accounts::Contacts::GroupInboxesController#index). Each person is told the
# conversation's own inbox and those of the others they see: all of them for an administrator,
# the inboxes they are a member of for an agent, none for anyone else.
#
# Narrowed where the payload leaves for one person: the conversation partial and the notification
# list for the requester, and ActionCableBroadcastJob for each pubsub token, since one broadcast
# reaches agents who see the group through different inboxes. A payload is narrowed wherever the
# conversation sits in it (the event itself, under `conversation` in a typing event, under
# `notification.primary_actor` in a notification), so a new event that carries one is covered too.
class Conversations::AudienceNarrowing
  KEY = :audience_inbox_ids

  # For a page of conversations, the requester's account user comes from the request and the
  # requester's memberships load once with the user, so a page costs no query per conversation.
  def self.ids_for(conversation, user)
    ids = conversation.audience_inbox_ids
    return ids if ids == [conversation.inbox_id]

    account_user = account_user_of(user, conversation.account_id)
    return ids if account_user&.administrator?

    seen = account_user ? user.inbox_members.map(&:inbox_id) : []
    ids & ([conversation.inbox_id] | seen)
  end

  def self.account_user_of(user, account_id)
    return unless user.is_a?(User)
    return Current.account_user if Current.user == user && Current.account_user&.account_id == account_id

    user.account_users.find_by(account_id: account_id)
  end

  # `data` as `user` may see it, for a payload rendered for one person.
  def self.payload_for(user, account_id, data)
    token = user.try(:pubsub_token)
    new(account_id: account_id, tokens: [token].compact).data_for(token, data)
  end

  # Whether any conversation in `data` carries an audience.
  def self.carries_audience?(data)
    case data
    when Hash then data.key?(KEY) || data.key?(KEY.to_s) || data.each_value.any? { |value| carries_audience?(value) }
    when Array then data.any? { |value| carries_audience?(value) }
    else false
    end
  end

  def initialize(account_id:, tokens:)
    @account_id = account_id
    @tokens = tokens
  end

  # What `token` receives: `data` with the audience of every conversation in it narrowed to what its
  # person sees, or `data` itself when it carries none.
  def data_for(token, data)
    return data unless self.class.carries_audience?(data)

    @audience_ids ||= audience_ids_in(data)
    narrow_tree(data, token)
  end

  private

  def narrow_tree(value, token)
    case value
    when Hash
      narrowed = value.transform_values { |item| narrow_tree(item, token) }
      key = [KEY, KEY.to_s].find { |candidate| value.key?(candidate) }
      key ? narrowed.merge(key => narrow(value, token)) : narrowed
    when Array then value.map { |item| narrow_tree(item, token) }
    else value
    end
  end

  def fetch(hash, key) = hash.key?(key) ? hash[key] : hash[key.to_s]

  def audience_ids_in(value)
    case value
    when Hash then Array(fetch(value, KEY)) | value.each_value.flat_map { |item| audience_ids_in(item) }
    when Array then value.flat_map { |item| audience_ids_in(item) }.uniq
    else []
    end
  end

  def narrow(conversation, token)
    ids = Array(fetch(conversation, KEY))
    own = fetch(conversation, :inbox_id)
    return ids if ids == [own]

    seen = visible[token]
    return ids if seen == :all

    ids.select { |id| id == own || seen.to_a.include?(id) }
  end

  # Per token, :all for an administrator of the account, the inboxes of the payload the person is
  # a member of for an agent, and nothing for a token of no person in the account. Memberships are
  # read for agents only, and only for the inboxes the payload names.
  def visible
    @visible ||= begin
      users = User.where(pubsub_token: @tokens).pluck(:pubsub_token, :id).to_h
      roles = AccountUser.where(account_id: @account_id, user_id: users.values).pluck(:user_id, :role).to_h
      agents = roles.reject { |_user_id, role| role == 'administrator' }.keys
      memberships = memberships_of(agents)
      users.select { |_token, user_id| roles.key?(user_id) }.transform_values do |user_id|
        roles[user_id] == 'administrator' ? :all : memberships.fetch(user_id, [])
      end
    end
  end

  def memberships_of(user_ids)
    return {} if user_ids.empty?

    InboxMember.joins(:inbox).where(user_id: user_ids, inbox_id: @audience_ids.to_a, inboxes: { account_id: @account_id })
               .pluck(:user_id, :inbox_id).group_by(&:first).transform_values { |rows| rows.map(&:last) }
  end
end

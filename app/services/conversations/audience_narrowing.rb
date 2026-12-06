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
# reaches agents who see the group through different inboxes. In an event the conversation sits at
# one of PATHS (the event itself, the conversation of a typing event, the primary actor of a
# notification), and only the hashes on that path are copied: a key of the same name anywhere else,
# a custom attribute say, is somebody's data and is left alone.
class Conversations::AudienceNarrowing
  KEY = :audience_inbox_ids
  PATHS = [[], [:conversation], [:notification, :primary_actor]].freeze

  # For a page of conversations, the requester's account user comes from the request and the
  # requester's memberships load once with the user, so a page costs no query per conversation.
  def self.ids_for(conversation, user)
    narrow_for_user(conversation.audience_inbox_ids, conversation.inbox_id, user, conversation.account_id)
  end

  # `data`, a conversation's push payload, as `user` may see it, for a list rendered for one person.
  def self.payload_for(user, account_id, data)
    ids = fetch(data, KEY)
    return data if ids.nil?

    data.merge(key_in(data) => narrow_for_user(Array(ids), fetch(data, :inbox_id), user, account_id))
  end

  def self.narrow_for_user(ids, own, user, account_id)
    return ids if ids == [own]

    account_user = account_user_of(user, account_id)
    return ids if account_user&.administrator?

    seen = account_user ? user.inbox_members.map(&:inbox_id) : []
    ids & ([own] | seen)
  end

  def self.account_user_of(user, account_id)
    return unless user.is_a?(User)
    return Current.account_user if Current.user == user && Current.account_user&.account_id == account_id

    user.account_users.find_by(account_id: account_id)
  end

  def self.fetch(hash, key)
    return unless hash.is_a?(Hash)

    hash.key?(key) ? hash[key] : hash[key.to_s]
  end

  def self.key_in(hash) = hash.key?(KEY) ? KEY : KEY.to_s

  # The conversations in `data` that carry an audience, as [path, hash] pairs.
  def self.audiences_in(data)
    PATHS.filter_map do |path|
      holder = path.reduce(data) { |node, key| fetch(node, key) }
      [path, holder] if holder.is_a?(Hash) && !fetch(holder, KEY).nil?
    end
  end

  def self.carries_audience?(data) = audiences_in(data).any?

  def initialize(account_id:, tokens:)
    @account_id = account_id
    @tokens = tokens
  end

  # What `token` receives: `data` with the audience of each conversation in it narrowed to what its
  # person sees, or `data` itself when it carries none.
  def data_for(token, data)
    audiences = self.class.audiences_in(data)
    return data if audiences.empty?

    @audience_ids ||= audiences.flat_map { |_path, holder| Array(self.class.fetch(holder, KEY)) }.uniq
    audiences.reduce(data) { |result, (path, holder)| replace_at(result, path, narrowed(holder, token)) }
  end

  private

  def narrowed(conversation, token)
    conversation.merge(self.class.key_in(conversation) => narrow(conversation, token))
  end

  # `data` with the hash at `path` swapped for `value`, copying only the hashes along the path.
  def replace_at(data, path, value)
    return value if path.empty?

    key = data.key?(path.first) ? path.first : path.first.to_s
    data.merge(key => replace_at(data[key], path.drop(1), value))
  end

  def narrow(conversation, token)
    ids = Array(self.class.fetch(conversation, KEY))
    own = self.class.fetch(conversation, :inbox_id)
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

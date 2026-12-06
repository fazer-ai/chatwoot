# How many unread conversations each group of cached sets holds (Conversations::UnreadCounts::Counter):
# an inbox, a label or a team over the inboxes the user sees. Counted from the sizes of the sets.
#
# A WhatsApp group's conversation sits in the set of every inbox it is on in (GroupAudience), so a
# total over several sets would count it once per inbox. Only a group on in more than one inbox can
# be in two sets, so those few conversations are looked up in the sets of each group of keys and
# the extra copies taken off, instead of reading every member of every set.
class Conversations::UnreadCounts::GroupedCounts
  # `keys_by_id` maps what is counted (an inbox, label or team id, or `:all`) to its set keys.
  def initialize(keys_by_id, account: nil)
    @keys_by_id = keys_by_id.transform_values { |keys| Array(keys).compact_blank.uniq }
    @account = account
  end

  def perform
    counts_by_key = store.counts_for_keys(@keys_by_id.values.flatten.uniq)
    copies = extra_copies
    positive { |id, keys| keys.sum { |key| counts_by_key[key].to_i } - copies.fetch(id, 0) }
  end

  private

  def positive
    @keys_by_id.each_with_object({}) do |(id, keys), result|
      count = yield(id, keys)
      result[id.to_s] = count if count.positive?
    end
  end

  # For each group of more than one key, how many times a shared conversation is counted beyond
  # the first set it is in.
  def extra_copies
    multi = @keys_by_id.select { |_id, keys| keys.size > 1 }
    ids = multi.empty? ? [] : shared_conversation_ids
    return {} if ids.empty?

    found = membership(multi.values.flatten.uniq, ids)
    multi.transform_values do |keys|
      ids.sum { |conversation_id| [keys.count { |key| found[[key, conversation_id]] } - 1, 0].max }
    end
  end

  # The account's group conversations seen through at least one real inbox: kept in the system
  # inbox, they sit in its set and in each of those inboxes' (GroupAudience#audience_inbox_ids), the
  # only ones in more than one inbox's set. None with groups switched off.
  def shared_conversation_ids
    return [] if @account.nil? || !GroupAudience.groups_enabled?

    shared_groups = GroupAudience.visible_rows.joins(:inbox).where(inboxes: { account_id: @account.id }).select(:contact_id)
    @account.conversations.group_type_group.where(contact_id: shared_groups).pluck(:id).map(&:to_s)
  end

  def membership(keys, ids)
    pairs = keys.product(ids)
    answers = Redis::Alfred.pipelined do |pipeline|
      pairs.each { |key, conversation_id| pipeline.sismember(key, conversation_id) }
    end
    pairs.zip(answers).to_h { |pair, answer| [pair, [true, 1].include?(answer)] }
  end

  def store
    ::Conversations::UnreadCounts::Store
  end
end

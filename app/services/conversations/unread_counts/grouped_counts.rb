# How many unread conversations each group of cached sets holds (Conversations::UnreadCounts::Counter):
# an inbox, a label or a team over the inboxes the user sees. A WhatsApp group's conversation sits
# in the set of every inbox it is on in (GroupAudience), so with groups on each conversation is
# counted once, by reading the members instead of only the sizes.
class Conversations::UnreadCounts::GroupedCounts
  # `keys_by_id` maps what is counted (an inbox, label or team id, or `:all`) to its set keys.
  def initialize(keys_by_id)
    @keys_by_id = keys_by_id
  end

  def perform
    GroupAudience.groups_enabled? ? distinct_counts : summed_counts
  end

  private

  def summed_counts
    counts_by_key = store.counts_for_keys(@keys_by_id.values.flatten)
    positive { |keys| keys.sum { |key| counts_by_key[key].to_i } }
  end

  def distinct_counts
    members_by_key = members_for_keys(@keys_by_id.values.flatten.compact_blank.uniq)
    positive { |keys| keys.flat_map { |key| members_by_key[key] || [] }.uniq.size }
  end

  def positive
    @keys_by_id.each_with_object({}) do |(id, keys), result|
      count = yield(keys)
      result[id.to_s] = count if count.positive?
    end
  end

  def members_for_keys(keys)
    return {} if keys.blank?

    members = Redis::Alfred.pipelined do |pipeline|
      keys.each { |key| pipeline.smembers(key) }
    end
    keys.zip(members).to_h
  end

  def store
    ::Conversations::UnreadCounts::Store
  end
end

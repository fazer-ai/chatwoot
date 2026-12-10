class Conversations::ViewerPresenceService
  include Events::Types

  # Frontend heartbeats every 20s; allow one missed beat before dropping the viewer.
  VIEWER_TTL = ENV.fetch('CONVERSATION_VIEWER_TTL', 45).to_i.seconds

  def initialize(conversation, user)
    @conversation = conversation
    @user = user
  end

  def open!
    prune_stale!
    touch!
    broadcast!
  end

  def heartbeat!
    removed = prune_stale!
    touch!
    broadcast! if removed.positive?
  end

  def close!
    remove!
    prune_stale!
    broadcast!
  end

  def viewers
    prune_stale!
    user_ids = active_user_ids
    return [] if user_ids.blank?

    users_by_id = User.where(id: user_ids).index_by(&:id)
    user_ids.filter_map { |id| users_by_id[id]&.push_event_data }
  end

  private

  def touch!
    Redis::Alfred.zadd(redis_key, Time.now.to_i, @user.id)
  end

  def remove!
    Redis::Alfred.with { |conn| conn.zrem(redis_key, @user.id) }
  end

  def prune_stale!
    range_end = "(#{(Time.zone.now - VIEWER_TTL).to_i}"
    Redis::Alfred.zremrangebyscore(redis_key, '-inf', range_end).to_i
  end

  def active_user_ids
    Redis::Alfred.zrangebyscore(redis_key, (Time.zone.now - VIEWER_TTL).to_i, '+inf').map(&:to_i)
  end

  def broadcast!
    Rails.configuration.dispatcher.dispatch(
      CONVERSATION_VIEWERS_CHANGED,
      Time.zone.now,
      conversation: @conversation,
      users: viewers
    )
  end

  def redis_key
    format(Redis::Alfred::CONVERSATION_VIEWERS, id: @conversation.id)
  end
end

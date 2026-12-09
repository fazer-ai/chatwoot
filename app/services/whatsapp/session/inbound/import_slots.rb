# How many history import batches may run at once across the whole instance, whatever the
# number of Sidekiq processes and threads.
#
# One pairing fans its dump out as a job per chat per frame, and with nothing holding them
# back 154 ran at once on a production instance: every host saturated and the web process
# answered 503 to live webhooks. Queue priority did not help, because once the imports held
# the threads and the CPU, a live job first in line still waited for the processor.
#
# It sits beside the chat lock (see Locks) and is taken before it: a batch whose chat is busy
# gives its slot back on the way out instead of holding the cap while it waits.
module Whatsapp::Session::Inbound::ImportSlots # rubocop:disable Metrics/ModuleLength
  # Raised when every slot is taken. The job files itself for later rather than retrying, so
  # waiting for a slot spends no retry budget.
  class Full < StandardError; end

  # One at a time unless the instance says otherwise. Four was enough to keep a pairing from
  # taking the instance down, and not enough to keep it from slowing everybody down: four
  # imports of a second or more each, on a host of four vCPUs that also serves the
  # dashboard, kept pages at one to eight seconds for the half hour a dump took. History is
  # never urgent, and an instance with the room to spare raises it.
  DEFAULT_CONCURRENCY = 1
  KEY = 'WHATSAPP::HISTORY_IMPORT_SLOTS'.freeze
  # A slot is a lease rather than a counter, because a worker killed mid-import never runs
  # its `ensure`: a counter would keep that slot forever, and a few kills would end history
  # import on the instance. The lease is the chat lock's, which is already how long a batch
  # is allowed to run.
  LEASE = Whatsapp::Session::Inbound::Locks::IMPORT_CHAT_LOCK_TTL
  # Taking a slot is a read and a write that must see the same set. Under contention the
  # optimistic transaction loses to another worker; losing a few times in a row is read as
  # no slot, and the job simply comes back later.
  ATTEMPTS = 5
  # Where a batch that found every slot taken waits. No Sidekiq process reads it, so nothing
  # in it runs until somebody moves it out: whoever gives a slot back, a batch that has just
  # joined it and finds a slot free, and the minute sweep for a slot nobody gave back.
  #
  # It replaced a fixed delay of 15 to 30 seconds, which left a freed slot idle until one of
  # the delayed batches happened to come back: at a cap of 1, twenty batches of 0.7 s took
  # 380 s. Sidekiq's scheduled poller runs every few seconds on its own, so no shorter delay
  # could have closed the gap either.
  WAITING_QUEUE = 'history_import_waiting'.freeze

  module_function

  # A batch woken for a slot is handed the slot, not just a turn at it: see `top_up`.
  # `woken` is the Sidekiq jid it was woken under, which is what its reservation is filed by.
  def with_slot(limit: concurrency, woken: nil)
    token = claim(limit, woken: woken)
    raise Full, "all #{limit} history import slots are taken" unless token

    begin
      yield
    ensure
      Redis::Alfred.with { |conn| conn.zrem(KEY, token) }
    end
  end

  # A positive whole number, or the default. Zero, a negative or a garbled value would
  # otherwise park every batch forever in silence, which is worse than the default cap.
  def concurrency
    value = Integer(ENV.fetch('HISTORY_IMPORT_MAX_CONCURRENCY', ''), exception: false)
    value&.positive? ? value : DEFAULT_CONCURRENCY
  end

  # Moves the oldest waiting batches, as many as there are free slots, to the head of the
  # queue they run from, so they are the next thing fetched there. Sidekiq pushes on the left
  # and fetches from the right: the block is taken off the right of the waiting queue and
  # pushed onto the right of the other in the same order, oldest outermost. One script, so a
  # batch is in one list or the other and never in neither.
  #
  # It moves exactly the batches `top_up` reserved for, which it read off the same end a
  # moment before. Nothing else takes from that end in between: the waiting queue is only
  # pushed on the left, and every wake holds WAKE_LOCK.
  WAKE = <<~LUA.freeze
    local count = tonumber(ARGV[1])
    if count <= 0 then return 0 end
    local batches = redis.call('LRANGE', KEYS[1], -count, -1)
    if #batches == 0 then return 0 end
    redis.call('LTRIM', KEYS[1], 0, -(#batches + 1))
    redis.call('RPUSH', KEYS[2], unpack(batches))
    return #batches
  LUA

  # A woken batch holds a reservation from the moment it is chosen until it claims its slot,
  # gives up on it, or the reservation runs out. Counted as taken, so the slot it was woken
  # for is not handed to a second batch, and not taken by a fresh batch that reached the
  # queue first.
  #
  # Without it every slot given back woke whoever looked first, and several looked: the
  # import giving it back, each batch that had just been turned away, the minute sweep. All
  # but one of the batches they woke found the slot gone, went back to waiting and woke
  # another on the way out. Measured in production during a pairing: dozens of Sidekiq
  # threads busy at once with batches that only came out to go back in, under a cap of four.
  #
  # Long enough for a woken batch to be fetched from the low queue behind live work, and short
  # enough that a reservation nobody claims (a worker killed in between) holds a slot for
  # minutes, not for the import's whole lease.
  WAKING_KEY = 'WHATSAPP::HISTORY_IMPORT_WAKING'.freeze
  WAKE_LEASE = 2.minutes

  # One wake at a time, because a wake reads the free slots and then reserves them, and two
  # doing that at once would both see the same free slot. Whoever finds it held leaves
  # WAKE_AGAIN behind instead of waiting, and the holder looks again once it is done, so a
  # slot given back during somebody else's wake is not left idle until the sweep.
  WAKE_LOCK = 'WHATSAPP::HISTORY_IMPORT_WAKE_LOCK'.freeze
  WAKE_AGAIN = 'WHATSAPP::HISTORY_IMPORT_WAKE_AGAIN'.freeze
  WAKE_LOCK_TTL = 10.seconds

  # Says how many it woke.
  def top_up(into:, limit: concurrency, waiting: "queue:#{WAITING_QUEUE}")
    woken = 0
    Redis::Alfred.with { |conn| conn.set(WAKE_AGAIN, '1', ex: WAKE_LOCK_TTL.to_i) }
    while (lock = take_wake_lock)
      begin
        Redis::Alfred.with { |conn| conn.del(WAKE_AGAIN) }
        woken += wake(into, limit, waiting)
      ensure
        Redis::Alfred.delete_if_equals(WAKE_LOCK, lock)
      end
      break unless Redis::Alfred.with { |conn| conn.exists?(WAKE_AGAIN) }
    end
    woken
  end

  def take_wake_lock
    token = SecureRandom.uuid
    Redis::Alfred.with { |conn| conn.set(WAKE_LOCK, token, nx: true, ex: WAKE_LOCK_TTL.to_i) } ? token : nil
  end

  # Reserves before it moves, so a batch fetched the instant it lands already finds its
  # reservation waiting for it. The count and the reservations are one decision, as in
  # `claim`: a fresh batch or a media drain that takes a slot in between aborts it and the
  # wake looks again, so only a batch that holds a reservation is moved.
  def wake(into, limit, waiting)
    batches = nil
    ATTEMPTS.times do
      batches = Redis::Alfred.with { |conn| reserve_once(conn, limit, waiting) }
      break if batches
    end
    return 0 if batches.blank?

    Sidekiq.redis { |conn| conn.call('EVAL', WAKE, 2, waiting, "queue:#{into}", batches.size) }
  end

  # The batches it reserved for: [] when there is nothing to wake, nil when a claim got in
  # between.
  def reserve_once(conn, limit, waiting)
    conn.watch(KEY, WAKING_KEY) do
      now = Time.now.to_f
      free = limit - conn.zcount(KEY, now, '+inf') - conn.zcount(WAKING_KEY, now, '+inf')
      batches = free.positive? ? Sidekiq.redis { |sidekiq| sidekiq.call('LRANGE', waiting, -free, -1) } : []
      next conn.unwatch && [] if batches.empty?

      reserved = conn.multi do |transaction|
        batches.filter_map { |batch| jid_of(batch) }.each { |jid| transaction.zadd(WAKING_KEY, now + WAKE_LEASE.to_i, jid) }
        transaction.expire(WAKING_KEY, WAKE_LEASE.to_i)
      end
      reserved && batches
    end
  end

  def jid_of(batch)
    JSON.parse(batch)['jid']
  rescue JSON::ParserError
    nil
  end

  # For a woken batch that will not claim its slot after all: dropped, skipped, or failed
  # before it got there. The reservation would run out on its own; giving it back lets the
  # next batch be woken now.
  def release_wake(jid)
    return if jid.blank?

    Redis::Alfred.with { |conn| conn.zrem(WAKING_KEY, jid) }
  end

  # Slots held plus slots reserved for a woken batch.
  def taken
    Redis::Alfred.with do |conn|
      now = Time.now.to_f
      conn.zcount(KEY, now, '+inf') + conn.zcount(WAKING_KEY, now, '+inf')
    end
  end

  # The slots are a sorted set of lease tokens scored by expiry, so a lease its holder never
  # gave back stops counting on its own, and the reservations are the same shape. WATCH makes
  # the count and the add one decision: a worker that took a slot or reserved one in between
  # aborts this transaction instead of both taking the last one.
  #
  # A woken batch does not count its own reservation against itself, and turns it into the
  # slot in the same transaction.
  def claim(limit, woken: nil)
    token = SecureRandom.uuid
    ATTEMPTS.times do
      outcome = Redis::Alfred.with { |conn| claim_once(conn, limit, token, woken) }
      return nil if outcome == :full
      return token if outcome
    end
    nil
  end

  def claim_once(conn, limit, token, woken)
    conn.watch(KEY, WAKING_KEY) do
      now = Time.now.to_f
      held = conn.zcount(KEY, now, '+inf') + conn.zcount(WAKING_KEY, now, '+inf')
      held -= 1 if woken && conn.zscore(WAKING_KEY, woken).to_f > now
      next conn.unwatch && :full if held >= limit

      conn.multi do |transaction|
        transaction.zremrangebyscore(KEY, '-inf', now)
        transaction.zremrangebyscore(WAKING_KEY, '-inf', now)
        transaction.zadd(KEY, now + LEASE.to_i, token)
        transaction.expire(KEY, LEASE.to_i)
        transaction.zrem(WAKING_KEY, woken) if woken
      end
    end
  end
end

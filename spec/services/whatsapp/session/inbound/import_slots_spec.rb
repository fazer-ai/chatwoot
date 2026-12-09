require 'rails_helper'

# The waiting queue is a Sidekiq queue, and moving a batch out of it is a list operation on
# the Redis Sidekiq runs on, which MockRedis does not stand in for. Each example uses keys
# of its own.
RSpec.describe Whatsapp::Session::Inbound::ImportSlots, :redis_streams do
  let(:redis) { Redis.new(Redis::Config.app) }
  let(:prefix) { "wactest:import_slots:#{SecureRandom.hex(8)}" }
  let(:waiting) { "#{prefix}:waiting" }
  let(:queue) { "#{prefix}:low" }
  let(:target) { "queue:#{queue}" }

  after do
    redis.del(waiting, target)
    redis.close
    [described_class::KEY, described_class::WAKING_KEY, described_class::WAKE_LOCK, described_class::WAKE_AGAIN].each do |key|
      Redis::Alfred.delete(key)
    end
  end

  # Sidekiq pushes on the left and fetches from the right, so the right end of a queue is
  # its head.
  def queued(*names) = redis.lpush(waiting, names)

  it 'wakes as many waiting batches as there are free slots, oldest first, to the head of the queue' do
    queued('first', 'second', 'third')
    redis.lpush(target, 'already-queued')
    described_class.claim(4)
    described_class.claim(4)

    woken = described_class.top_up(into: queue, limit: 4, waiting: waiting)

    expect(woken).to eq(2)
    expect(redis.lrange(waiting, 0, -1)).to eq(['third'])
    expect(redis.lrange(target, -2, -1)).to eq(%w[second first])
  end

  it 'wakes nobody while every slot is taken' do
    queued('first')
    2.times { described_class.claim(2) }

    expect(described_class.top_up(into: queue, limit: 2, waiting: waiting)).to eq(0)
    expect(redis.llen(waiting)).to eq(1)
  end

  it 'stops at an empty waiting queue' do
    queued('only')

    expect(described_class.top_up(into: queue, limit: 4, waiting: waiting)).to eq(1)
    expect(redis.lrange(target, 0, -1)).to eq(['only'])
  end

  # A woken batch the way Sidekiq stores it, which is how a reservation knows it.
  def batch(jid) = { 'jid' => jid, 'class' => 'Whatsapp::Baileys::HistoryImportJob' }.to_json

  describe 'the slot a wake hands over' do
    # Every slot given back used to wake whoever looked first, and several looked at once:
    # all but one of the batches they woke went straight back to waiting.
    it 'wakes one batch for one free slot, however many times it is asked' do
      redis.lpush(waiting, [batch('first'), batch('second'), batch('third')])

      woken = Array.new(3) { described_class.top_up(into: queue, limit: 1, waiting: waiting) }

      expect(woken).to eq([1, 0, 0])
      expect(redis.lrange(target, 0, -1).map { |raw| JSON.parse(raw)['jid'] }).to eq(['first'])
      expect(redis.llen(waiting)).to eq(2)
    end

    # A claim that lands between the count and the reservation aborts the reservation (WATCH),
    # and a batch with no reservation is not moved: it would only find the slot gone and go
    # straight back to waiting.
    it 'moves nothing when a claim got in before the reservation' do
      redis.lpush(waiting, batch('woken'))
      allow(Redis::Alfred).to receive(:with).and_wrap_original do |original, &block|
        original.call do |conn|
          allow(conn).to receive(:multi).and_return(nil)
          block.call(conn)
        end
      end

      expect(described_class.top_up(into: queue, limit: 1, waiting: waiting)).to eq(0)
      expect(redis.llen(waiting)).to eq(1)
      expect(redis.llen(target)).to eq(0)
    end

    it 'keeps the slot for the batch it woke against a batch that arrives fresh' do
      redis.lpush(waiting, batch('woken'))
      described_class.top_up(into: queue, limit: 1, waiting: waiting)

      expect(described_class.claim(1)).to be_nil
      expect(described_class.claim(1, woken: 'woken')).to be_present
    end

    it 'turns the reservation into the slot, so the next wake still finds none free' do
      redis.lpush(waiting, [batch('woken'), batch('next')])
      described_class.top_up(into: queue, limit: 1, waiting: waiting)
      described_class.claim(1, woken: 'woken')

      expect(described_class.top_up(into: queue, limit: 1, waiting: waiting)).to eq(0)
      expect(described_class.taken).to eq(1)
    end

    it 'gives the slot to the next batch once a woken one lets its reservation go' do
      redis.lpush(waiting, [batch('woken'), batch('next')])
      described_class.top_up(into: queue, limit: 1, waiting: waiting)

      described_class.release_wake('woken')

      expect(described_class.top_up(into: queue, limit: 1, waiting: waiting)).to eq(1)
    end

    # A worker killed between the wake and the claim never gives it back.
    it 'stops holding a reservation nobody claimed once it runs out' do
      redis.lpush(waiting, [batch('lost'), batch('next')])
      described_class.top_up(into: queue, limit: 1, waiting: waiting)

      travel(described_class::WAKE_LEASE + 1.second) do
        expect(described_class.top_up(into: queue, limit: 1, waiting: waiting)).to eq(1)
      end
    end

    # Whoever finds a wake in progress leaves a note instead of waiting, and the wake in
    # progress looks again before it is done, so a slot freed meanwhile is not left idle.
    it 'looks again before leaving when somebody asked while it held the lock' do
      redis.lpush(waiting, [batch('first'), batch('second')])
      calls = 0
      allow(described_class).to receive(:wake).and_wrap_original do |original, *args|
        calls += 1
        # A slot given back during this wake: its holder finds the lock taken and leaves.
        expect(described_class.top_up(into: queue, limit: 2, waiting: waiting)).to eq(0) if calls == 1
        original.call(*args)
      end

      described_class.top_up(into: queue, limit: 1, waiting: waiting)

      expect(calls).to eq(2)
    end

    it 'wakes for a slot given back while another wake held the lock' do
      redis.lpush(waiting, [batch('first'), batch('second')])
      held = described_class.take_wake_lock
      expect(described_class.top_up(into: queue, limit: 1, waiting: waiting)).to eq(0)
      Redis::Alfred.delete_if_equals(described_class::WAKE_LOCK, held)

      expect(described_class.top_up(into: queue, limit: 1, waiting: waiting)).to eq(1)
    end
  end

  it 'holds one import at a time unless the instance says otherwise' do
    expect(described_class::DEFAULT_CONCURRENCY).to eq(1)
    expect(described_class.concurrency).to eq(1)
  end

  # No Sidekiq process may read it, or a waiting batch would run on its own and the cap
  # would be a queue in name only.
  it 'is a queue no Sidekiq process reads' do
    queues = YAML.safe_load(ERB.new(Rails.root.join('config/sidekiq.yml').read).result, permitted_classes: [Symbol])
    names = queues[:queues].map { |entry| Array(entry).first.to_s }

    expect(names).to include(Whatsapp::Baileys::HistoryImportJob.queue_name)
    expect(names).not_to include(described_class::WAITING_QUEUE)
  end
end

# Load test of moving WhatsApp groups from the system inbox to replicas (#1134), on a synthetic account
# with the shape of the largest account served today (WhatsappGroupReplicaLoadTest#shape) and no real
# data: every group held by the system inbox with its history, a share of it sent by the account's own
# numbers, then Whatsapp::Groups::ReplicaMigration run over all of them while a delivery of the largest
# group keeps asking for that group's lock.
#
#   bundle exec rails whatsapp_groups:replica_migration_load_test
#
# Knobs as in the replica load test (INBOXES, HISTORY, INDIVIDUAL, MEDIA_RATE), plus OWN_RATE (0.05), the
# share of the history the account's numbers sent. Refuses to run in production. Writes the result as
# JSON to OUT when given. Both passes, the move and its rollback, touch only the synthetic account's groups
# and rules, so an account already on the database is left as it is.
namespace :whatsapp_groups do
  desc 'Synthetic load test of moving WhatsApp groups from the system inbox to replicas'
  task replica_migration_load_test: :environment do
    abort 'Refusing to run in production' if Rails.env.production?

    WhatsappGroupReplicaMigrationLoadTest.new.run
  end
end

# A benchmark harness, not application code.
# rubocop:disable Metrics/AbcSize, Rails/SkipsModelValidations
class WhatsappGroupReplicaMigrationLoadTest < WhatsappGroupReplicaLoadTest
  def run
    ENV['WHATSAPP_GROUPS_ENABLED'] = 'true'
    ActiveJob::Base.queue_adapter = :test
    account, groups = seed_held_groups
    analyze
    before = sizes
    database_before = database_size
    result = migrate(groups)
    analyze
    report(shape: shape.merge(own_rate: own_rate, system_messages: Message.where(inbox_id: system_inbox(account)).count),
           migration: result, growth: diff(sizes, before), database_growth_bytes: database_size - database_before,
           replicas: Conversation.group_replicas.where(account_id: account.id).count,
           replica_rows: Message.where(conversation_id: Conversation.group_replicas.where(account_id: account.id).select(:id)).count,
           rollback: roll_back(account, groups))
  end

  # The rollback (MigrateWhatsappGroupsToReplicas#down) over the same groups, with the connection's own
  # statement timeout, as a deploy runs it.
  def roll_back(account, groups)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Whatsapp::Groups::ReplicaMigration::Rollback.new(group_ids: group_ids(groups), account_ids: [account.id]).perform
    { seconds: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2),
      statement_timeout: ActiveRecord::Base.connection.select_value('SHOW statement_timeout') }
  end

  private

  def own_rate = ENV.fetch('OWN_RATE', '0.05').to_f
  def group_ids(groups) = groups.map { |group| group[:contact].id }

  def seed_held_groups
    account = Account.create!(name: "Replica migration load test #{SecureRandom.hex(3)}", settings: {})
    inboxes = create_inboxes(account)
    groups = create_groups(account, inboxes)
    seed_system_inbox(account, groups)
    groups.each { |group| mark_own_messages(account, group) }
    seed_individual(account, inboxes)
    [account, groups]
  end

  def system_inbox(account) = Whatsapp::Groups::SystemInbox.find(account)

  # OWN_RATE of the history as written by one of the group's member numbers.
  def mark_own_messages(account, group)
    ids = Message.where(inbox_id: system_inbox(account).id, conversation_id: Conversation.where(contact_id: group[:contact].id).select(:id))
                 .pluck(:id).select { @random.rand < own_rate }
    ids.each_slice(1000) do |slice|
      Message.where(id: slice).update_all(message_type: 1, sender_type: nil, sender_id: nil,
                                          sent_via_inbox_id: group[:inboxes].sample(random: @random).id)
    end
  end

  # Every group moved in one run, as the deploy does, timed as a whole and per group, with a prober
  # asking for the largest group's lock the whole time, as a live delivery of it would.
  def migrate(groups)
    largest = groups.max_by { |group| group[:inboxes].size }
    waits = []
    held = []
    probe = start_probe(largest[:contact], waits)
    instrument_lock(held)
    started = clock
    moved = Whatsapp::Groups::ReplicaMigration.new(group_ids: group_ids(groups)).perform
    total = clock - started
    @probing = false
    probe.join
    { groups_moved: moved.size, total_seconds: total.round(2), per_group: stats(@per_group),
      locked_step: stats(held), largest_group_inboxes: largest[:inboxes].size,
      largest_group_seconds: @per_group_by_id[largest[:contact].id].round(2),
      probe_lock_waits: waits.empty? ? nil : stats(waits), probe_samples: waits.size }
  end

  # The longest a delivery of a group can wait on its lock is the step the move takes it for.
  def instrument_lock(held)
    @per_group = []
    @per_group_by_id = {}
    test = self
    Whatsapp::Groups::ReplicaMigration.prepend(Module.new do
      define_method(:migrate) do |group_contact|
        started = test.send(:clock)
        super(group_contact).tap do
          spent = test.send(:clock) - started
          test.instance_variable_get(:@per_group) << spent
          test.instance_variable_get(:@per_group_by_id)[group_contact.id] = spent
        end
      end
    end)
    Whatsapp::Groups::ReplicaMigration::Copier.prepend(Module.new do
      define_method(:catch_up) do |**kwargs|
        started = test.send(:clock)
        super(**kwargs).tap { held << (test.send(:clock) - started) }
      end
    end)
  end

  def start_probe(group_contact, waits)
    @probing = true
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        while @probing
          contact = Contact.find(group_contact.id)
          started = clock
          Whatsapp::Groups::SystemInbox.under_group_lock(contact) { waits << (clock - started) }
          sleep 0.05
        end
      end
    rescue StandardError => e
      warn "probe: #{e.class}: #{e.message}"
    end
  end

  def sizes
    %w[messages group_message_contents attachments conversations taggings].to_h do |table|
      row = ActiveRecord::Base.connection.select_one(<<~SQL.squish)
        SELECT pg_relation_size('#{table}') AS heap, pg_indexes_size('#{table}') AS indexes,
               pg_total_relation_size('#{table}') AS total, (SELECT count(*) FROM #{table}) AS rows
      SQL
      [table, row.transform_values(&:to_i)]
    end
  end

  def database_size = ActiveRecord::Base.connection.select_value('SELECT pg_database_size(current_database())').to_i
end
# rubocop:enable Metrics/AbcSize, Rails/SkipsModelValidations

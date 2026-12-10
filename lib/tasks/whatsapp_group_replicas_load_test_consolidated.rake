# Load test for the consolidated view of WhatsApp group replicas (#1131), on the shape of the replicas
# load test (#1128, lib/tasks/whatsapp_group_replicas_load_test.rake): one synthetic account with the
# replicas switch on, an administrator who sees every inbox, and for each consolidated path its plain
# reference.
#
#   bundle exec rails whatsapp_groups:consolidation_load_test
#
# Same knobs as the replicas load test (INBOXES, HISTORY, INDIVIDUAL, MEDIA_RATE), plus RUNS (30
# measured runs after 5 warm-ups). Refuses to run in production. Writes the result as JSON to OUT
# when given.
#
# Named to load after lib/tasks/whatsapp_group_replicas_load_test.rake (Rails loads the task files in
# name order), whose harness this one extends.
namespace :whatsapp_groups do
  desc 'Synthetic load test of the consolidated view of WhatsApp group replicas'
  task consolidation_load_test: :environment do
    abort 'Refusing to run in production' if Rails.env.production?

    WhatsappGroupConsolidationLoadTest.new.run
  end
end

# A benchmark harness, not application code.
# rubocop:disable Rails/SkipsModelValidations
class WhatsappGroupConsolidationLoadTest < WhatsappGroupReplicaLoadTest
  WARMUPS = 5

  def run
    ENV['WHATSAPP_GROUPS_ENABLED'] = 'true'
    ActiveJob::Base.queue_adapter = :test
    @runs = ENV.fetch('RUNS', '30').to_i
    account, inboxes, groups = seed(replicas: true)
    spread_activity(account)
    analyze
    admin = User.create!(name: 'Load admin', email: "load-#{SecureRandom.hex(4)}@example.test", password: "Pw#{SecureRandom.hex(8)}!",
                         confirmed_at: Time.current)
    AccountUser.create!(account: account, user: admin, role: :administrator)
    largest = groups.max_by { |group| group[:inboxes].size }
    report({ shape: shape.merge(runs: @runs, warmups: WARMUPS), list: lists(account, admin, inboxes.first),
             counts: counts(account, admin, inboxes.first), open: opens(account, admin, largest) })
  end

  private

  # Every replica's activity at a different time, so the list has an order to keep.
  def spread_activity(account)
    Conversation.where(account_id: account.id).find_each do |conversation|
      conversation.update_columns(last_activity_at: @random.rand(30 * 24 * 60).minutes.ago, agent_last_seen_at: 2.hours.ago)
    end
  end

  def as(account, admin)
    Current.account = account
    Current.user = admin
    yield
  ensure
    Current.reset
  end

  def lists(account, admin, inbox)
    as(account, admin) do
      {
        consolidated: timed_runs { render_page(ConversationFinder.new(admin, { status: 'open' }).perform) },
        by_inbox: timed_runs { render_page(ConversationFinder.new(admin, { status: 'open', inbox_id: inbox.id }).perform) },
        switch_off: with_switch_off(account) { timed_runs { render_page(ConversationFinder.new(admin, { status: 'open' }).perform) } },
        entries_on_first_page: ConversationFinder.new(admin, { status: 'open' }).perform[:conversations].count { |c| c.group_entry.present? }
      }
    end
  end

  def counts(account, admin, inbox)
    as(account, admin) do
      {
        consolidated: timed_runs { ConversationFinder.new(admin, { status: 'open' }).perform_meta_only },
        by_inbox: timed_runs { ConversationFinder.new(admin, { status: 'open', inbox_id: inbox.id }).perform_meta_only },
        switch_off: with_switch_off(account) { timed_runs { ConversationFinder.new(admin, { status: 'open' }).perform_meta_only } },
        consolidated_all_count: ConversationFinder.new(admin, { status: 'open' }).perform_meta_only[:count][:all_count],
        switch_off_all_count: with_switch_off(account) { ConversationFinder.new(admin, { status: 'open' }).perform_meta_only[:count][:all_count] }
      }
    end
  end

  # Opening the largest group consolidated (first page of the timeline and the replicas panel) and
  # its replica plain, and a one-to-one conversation with a history of the same length.
  def opens(account, admin, largest)
    context = { user: admin, account: account, account_user: AccountUser.find_by(account: account, user: admin) }
    replica = Conversation.where(account_id: account.id, contact_id: largest[:contact].id).order(last_activity_at: :desc).first
    individual = long_individual(account, replica.inbox)
    as(account, admin) do
      {
        consolidated_timeline: timed_runs { consolidated_page(replica, context) },
        consolidated_panel: timed_runs { Whatsapp::Groups::Consolidation.visible_replicas(replica, context).map(&:status) },
        replica_timeline: timed_runs { MessageFinder.new(replica, {}, user_context: context).perform.map(&:push_event_data) },
        individual_timeline: timed_runs { MessageFinder.new(individual, {}).perform.map(&:push_event_data) },
        consolidated_scrolled_back: scrolled_back(replica, context)
      }
    end
  end

  def consolidated_page(replica, context)
    MessageFinder.new(replica, { consolidated: true }, user_context: context).perform.map(&:push_event_data)
  end

  def scrolled_back(replica, context)
    middle = replica.messages.reorder(:id).offset(@history / 2).first
    timed_runs { MessageFinder.new(replica, { consolidated: true, before: middle.id }, user_context: context).perform.map(&:push_event_data) }
  end

  def long_individual(account, inbox)
    contact = Contact.create!(account: account, name: 'Long customer', phone_number: '+5531999990000')
    row = ContactInbox.create!(contact: contact, inbox: inbox, source_id: '5531999990000')
    conversation = Conversation.create!(account: account, inbox: inbox, contact: contact, contact_inbox: row)
    @history.times.each_slice(BATCH) do |slice|
      Message.insert_all!(slice.map do |n|
        message_row(account.id, conversation.id, inbox.id, n.even? ? 0 : 1, n.even? ? contact.id : nil, n.even? ? 'Contact' : nil,
                    (@history - n).minutes.ago)
      end)
    end
    conversation
  end

  def with_switch_off(account)
    settings = account.settings
    account.update_columns(settings: settings.merge('whatsapp_group_replicas' => false))
    Current.account = account.reload
    yield
  ensure
    account.update_columns(settings: settings)
    Current.account = account.reload
  end

  # The list as the dashboard gets it: the page, its message summaries and the JSON of each row.
  def render_page(result)
    conversations = Conversations::MessageSummaryLoader.new(result[:conversations]).perform
    ApplicationController.render(template: 'api/v1/accounts/conversations/index', formats: [:json],
                                 assigns: { conversations: conversations, conversations_count: result[:count] })
  end

  def timed_runs(&)
    WARMUPS.times(&)
    durations = Array.new(@runs) do
      started = clock
      yield
      clock - started
    end
    stats(durations).merge(p50_ms: stats(durations)[:median_ms])
  end
end
# rubocop:enable Rails/SkipsModelValidations

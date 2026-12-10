# Load test for WhatsApp group replicas (#1128). Builds two synthetic accounts with the shape of the
# largest account served today and no real data, one with the replicas switch off (groups in the
# system inbox) and one with it on, and measures ingestion, conversation list latency, conversation
# open latency and table and index sizes in each.
#
#   bundle exec rails whatsapp_groups:replica_load_test
#
# Knobs (environment): INBOXES (90), HISTORY (2000 messages per group), INDIVIDUAL (3000
# conversations of 8 messages), LIVE (40 live group messages per measured group), MEDIA_RATE (0.1).
# Refuses to run in production. Writes the result as JSON to OUT when given.
namespace :whatsapp_groups do
  desc 'Synthetic load test of WhatsApp group replicas, switch off and on'
  task replica_load_test: :environment do
    abort 'Refusing to run in production' if Rails.env.production?

    WhatsappGroupReplicaLoadTest.new.run
  end
end

# A benchmark harness, not application code: bulk inserts and long measuring methods on purpose.
# rubocop:disable Metrics/ClassLength, Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
# rubocop:disable Metrics/MethodLength, Metrics/ParameterLists, Rails/SkipsModelValidations
class WhatsappGroupReplicaLoadTest
  TOKEN = 'load-test-token'.freeze
  # 45 groups over 184 inbox memberships, the largest in 44 inboxes, as measured on the largest account.
  GROUP_SIZES = ([44, 20, 14, 10, 8, 6, 5, 5, 4, 4] + ([2] * 25) + ([1] * 10)).freeze
  BATCH = 5000

  # A file the handler stores in place of the provider's download: the test measures our side.
  module FakeDownload
    def download_attachment_file
      file = Tempfile.new(['load', '.jpg'])
      file.binmode
      file.write('jpeg' * 256)
      file.rewind
      file
    end
  end

  # No provider behind the synthetic numbers: the read receipt goes nowhere.
  module NoReceipts
    def received_messages(_messages, _conversation) = nil
  end

  def initialize
    @inboxes = ENV.fetch('INBOXES', '90').to_i
    @history = ENV.fetch('HISTORY', '2000').to_i
    @individual = ENV.fetch('INDIVIDUAL', '3000').to_i
    @live = ENV.fetch('LIVE', '40').to_i
    @media_rate = ENV.fetch('MEDIA_RATE', '0.1').to_f
    @random = Random.new(1128)
  end

  def run
    Whatsapp::IncomingMessageBaileysService.prepend(FakeDownload)
    Channel::Whatsapp.prepend(NoReceipts)
    ENV['WHATSAPP_GROUPS_ENABLED'] = 'true'
    ActiveJob::Base.queue_adapter = :test
    results = { shape: shape }
    results[:off] = measure(replicas: false)
    results[:on] = measure(replicas: true)
    report(results)
  end

  private

  def shape
    { inboxes: @inboxes, groups: GROUP_SIZES.size, memberships: GROUP_SIZES.sum, largest_group_inboxes: GROUP_SIZES.max,
      history_messages_per_group: @history, individual_conversations: @individual, live_messages_per_measured_group: @live,
      media_rate: @media_rate }
  end

  def measure(replicas:)
    sizes_before = table_sizes
    account, inboxes, groups = seed(replicas: replicas)
    analyze
    seeded = diff(table_sizes, sizes_before)
    admin = User.create!(name: 'Load admin', email: "load-#{SecureRandom.hex(4)}@example.test", password: "Pw#{SecureRandom.hex(8)}!",
                         confirmed_at: Time.current)
    AccountUser.create!(account: account, user: admin, role: :administrator)
    largest = groups.max_by { |group| group[:inboxes].size }
    middle = groups.find { |group| group[:inboxes].size == 4 }
    {
      seeded_sizes: seeded,
      ingestion_largest: ingest(account, largest, prefix: 'L'),
      ingestion_four_inboxes: ingest(account, middle, prefix: 'M'),
      ingestion_individual: ingest_individual(account, inboxes.first),
      list: list_latency(account, admin, inboxes.first),
      open: open_latency(account, largest, inboxes.first, replicas: replicas),
      search: search_latency(account, admin)
    }
  end

  # --- seed -----------------------------------------------------------------------------------

  def seed(replicas:)
    account = Account.create!(name: "Replica load test #{replicas ? 'on' : 'off'} #{SecureRandom.hex(3)}",
                              settings: { 'whatsapp_group_replicas' => replicas })
    inboxes = create_inboxes(account)
    groups = create_groups(account, inboxes)
    replicas ? seed_replicas(account, groups) : seed_system_inbox(account, groups)
    seed_individual(account, inboxes)
    [account, inboxes, groups]
  end

  def create_inboxes(account)
    now = Time.current
    channel_ids = Channel::Whatsapp.insert_all!(
      (1..@inboxes).map do |n|
        { account_id: account.id, phone_number: format('+55119%08d', (account.id * 1000) + n), provider: 'baileys',
          provider_config: { 'webhook_verify_token' => TOKEN, 'provider_url' => 'http://baileys.invalid' },
          created_at: now, updated_at: now }
      end, returning: :id
    ).rows.flatten
    Inbox.insert_all!(channel_ids.each_with_index.map do |channel_id, index|
      { account_id: account.id, channel_id: channel_id, channel_type: 'Channel::Whatsapp', name: "Synthetic #{index + 1}",
        created_at: now, updated_at: now }
    end)
    account.inboxes.where(channel_type: 'Channel::Whatsapp').order(:id).to_a
  end

  def create_groups(account, inboxes)
    GROUP_SIZES.each_with_index.map do |size, index|
      jid_id = format('1203630%011d', (account.id * 100) + index)
      contact = Contact.create!(account: account, name: "Synthetic group #{index + 1}", identifier: "#{jid_id}@g.us", group_type: :group)
      members = inboxes.sample(size, random: @random)
      rows = members.map do |inbox|
        ContactInbox.create!(contact: contact, inbox: inbox, source_id: jid_id, group_enabled: true, group_filed_since: 1.year.ago)
      end
      { contact: contact, jid_id: jid_id, inboxes: members, rows: rows }
    end
  end

  def participants(account)
    @participants ||= {}
    @participants[account.id] ||= Array.new(60) do |n|
      Contact.create!(account: account, name: "Participant #{n}", phone_number: format('+55219%08d', (account.id * 1000) + n))
    end
  end

  def seed_system_inbox(account, groups)
    groups.each do |group|
      row = Whatsapp::Groups::SystemInbox.row_for!(group[:contact])
      Whatsapp::Groups::SystemInbox.move_boundary!(row, 1.year.ago)
      conversation = Conversation.create!(account: account, inbox: row.inbox, contact: group[:contact], contact_inbox: row, group_type: :group)
      insert_history(account, conversation, @history, group: group)
    end
  end

  def seed_replicas(account, groups)
    groups.each do |group|
      conversations = group[:rows].map do |row|
        Conversation.create!(account: account, inbox: row.inbox, contact: group[:contact], contact_inbox: row, group_type: :group)
      end
      insert_shared_history(account, group, conversations)
    end
  end

  def seed_individual(account, inboxes)
    now = Time.current
    contacts = Contact.insert_all!(Array.new(@individual) do |n|
      { account_id: account.id, name: "Customer #{n}", phone_number: format('+55319%08d', (account.id * 100_000) + n), created_at: now,
        updated_at: now }
    end, returning: :id).rows.flatten
    rows = ContactInbox.insert_all!(contacts.each_with_index.map do |contact_id, n|
      { contact_id: contact_id, inbox_id: inboxes[n % inboxes.size].id, source_id: "ind#{account.id}-#{n}", created_at: now, updated_at: now }
    end, returning: %i[id contact_id inbox_id]).rows
    conversations = Conversation.insert_all!(rows.map do |id, contact_id, inbox_id|
      { account_id: account.id, inbox_id: inbox_id, contact_id: contact_id, contact_inbox_id: id, status: 0,
        last_activity_at: now - @random.rand(30).days, created_at: now, updated_at: now }
    end, returning: %i[id inbox_id contact_id]).rows
    conversations.each_slice(BATCH / 8) do |slice|
      Message.insert_all!(slice.flat_map do |id, inbox_id, contact_id|
        Array.new(8) do |n|
          message_row(account.id, id, inbox_id, n.even? ? 0 : 1, n.even? ? contact_id : nil, n.even? ? 'Contact' : nil, now - (8 - n).minutes)
        end
      end)
    end
  end

  def message_row(account_id, conversation_id, inbox_id, type, sender_id, sender_type, at, content: synthetic_text, source_id: nil,
                  attributes: { 'external_created_at' => at.to_i }, shared: nil)
    { account_id: account_id, conversation_id: conversation_id, inbox_id: inbox_id, message_type: type, sender_id: sender_id,
      sender_type: sender_type, content: content, processed_message_content: content, source_id: source_id,
      content_attributes: attributes.to_json, group_message_content_id: shared, created_at: at, updated_at: at }
  end

  def synthetic_text
    words = %w[bom dia pessoal reuniao amanha cliente proposta enviado ok obrigado pedido entrega boleto horario confirmado]
    Array.new(2 + @random.rand(5)) { words.sample(random: @random) }.join(' ')
  end

  def insert_history(account, conversation, count, group:)
    senders = participants(account)
    count.times.each_slice(BATCH) do |slice|
      ids = Message.insert_all!(slice.map do |n|
        at = (count - n).minutes.ago
        message_row(account.id, conversation.id, conversation.inbox_id, 0, senders[n % senders.size].id, 'Contact', at,
                    source_id: "#{group[:jid_id]}-H#{n}", attributes: { 'external_created_at' => at.to_i,
                                                                        Whatsapp::Groups::Admission::DELIVERED_BY => group[:inboxes].first.id })
      end, returning: %i[id source_id]).rows
      attach_media(account, ids)
    end
  end

  def insert_shared_history(account, group, conversations)
    senders = participants(account)
    @history.times.each_slice(BATCH) do |slice|
      now = Time.current
      shared = GroupMessageContent.insert_all!(slice.map do |n|
        at = (@history - n).minutes.ago
        { account_id: account.id, group_contact_id: group[:contact].id, source_id: "#{group[:jid_id]}-H#{n}", content: synthetic_text,
          processed_message_content: nil, content_attributes: { 'external_created_at' => at.to_i }, created_at: now, updated_at: now }
      end, returning: %i[id source_id]).rows.to_h { |id, source_id| [source_id, id] }
      holders = {}
      conversations.each do |conversation|
        rows = Message.insert_all!(slice.map do |n|
          source_id = "#{group[:jid_id]}-H#{n}"
          message_row(account.id, conversation.id, conversation.inbox_id, 0, senders[n % senders.size].id, 'Contact', (@history - n).minutes.ago,
                      content: nil, source_id: source_id, attributes: {}, shared: shared[source_id])
        end, returning: %i[id source_id]).rows
        rows.each { |id, source_id| holders[source_id] ||= id }
      end
      media = attach_media(account, holders.map { |source_id, id| [id, source_id] })
      media.each { |message_id, source_id| GroupMessageContent.where(id: shared[source_id]).update_all(attachments_message_id: message_id) } # rubocop:disable Rails/SkipsModelValidations
    end
  end

  # One image in MEDIA_RATE of the messages, as an attachment row (the file itself is not the cost
  # measured here: replicas share it either way).
  def attach_media(account, ids)
    picked = ids.select { @random.rand < @media_rate }
    return [] if picked.empty?

    now = Time.current
    Attachment.insert_all!(picked.map { |id, _| { account_id: account.id, message_id: id, file_type: 0, created_at: now, updated_at: now } })
    picked
  end

  # --- measurements ---------------------------------------------------------------------------

  # Every inbox of the group delivers each live message, as WhatsApp does; one in MEDIA_RATE is a photo.
  def ingest(account, group, prefix:)
    group_jid = "#{group[:jid_id]}@g.us"
    durations = Array.new(@live) do |n|
      photo = @random.rand < @media_rate
      raw = live_message("#{prefix}#{account.id}LIVE#{n}", group_jid, photo: photo)
      started = clock
      group[:inboxes].each do |inbox|
        Whatsapp::IncomingMessageBaileysService.new(inbox: inbox, params: { webhookVerifyToken: TOKEN, event: 'messages.upsert',
                                                                            data: { type: 'notify', messages: [raw] } }).perform
      end
      clock - started
    end
    stats(durations).merge(deliveries_per_message: group[:inboxes].size,
                           per_delivery_ms: ((durations.sum / durations.size) * 1000 / group[:inboxes].size).round(2))
  end

  # The reference: the same number of one-to-one messages, one delivery each.
  def ingest_individual(account, inbox)
    durations = Array.new(@live) do |n|
      raw = { key: { id: "I#{account.id}LIVE#{n}", remoteJid: [format('5531%09d', n), 's.whatsapp.net'].join('@'), fromMe: false }, pushName: 'Customer',
              messageTimestamp: Time.current.to_i, message: { conversation: synthetic_text } }
      started = clock
      Whatsapp::IncomingMessageBaileysService.new(inbox: inbox, params: { webhookVerifyToken: TOKEN, event: 'messages.upsert',
                                                                          data: { type: 'notify', messages: [raw] } }).perform
      clock - started
    end
    stats(durations)
  end

  def live_message(id, group_jid, photo:)
    message = photo ? { imageMessage: { caption: 'foto', mimetype: 'image/jpeg', url: 'https://x/y' } } : { conversation: synthetic_text }
    { key: { id: id, remoteJid: group_jid, fromMe: false, participant: '5521900000001@s.whatsapp.net' }, pushName: 'Participant',
      messageTimestamp: Time.current.to_i, message: message }
  end

  def list_latency(account, admin, inbox)
    Current.account = account
    Current.user = admin
    unfiltered = timed(20) { render_list(ConversationFinder.new(admin, { status: 'open', assignee_type: 'all' }).perform) }
    by_inbox = timed(20) { render_list(ConversationFinder.new(admin, { status: 'open', assignee_type: 'all', inbox_id: inbox.id }).perform) }
    { unfiltered: unfiltered, by_inbox: by_inbox }
  ensure
    Current.reset
  end

  def render_list(result)
    result[:conversations].each { |conversation| Conversations::EventDataPresenter.new(conversation).push_data }
  end

  def open_latency(account, group, inbox, replicas:)
    conversation = if replicas
                     Conversation.where(account_id: account.id, contact_id: group[:contact].id).order(:id).first
                   else
                     Conversation.where(account_id: account.id, contact_id: group[:contact].id).first
                   end
    _ = inbox
    first_page = timed(20) { MessageFinder.new(conversation, {}).perform.map(&:push_event_data) }
    older = conversation.messages.reorder(:id).offset(@history / 2).first
    scrolled = timed(20) { MessageFinder.new(conversation, { before: older.id }).perform.map(&:push_event_data) }
    { first_page: first_page, scrolled_back: scrolled }
  end

  def search_latency(account, admin)
    Current.account = account
    Current.user = admin
    timed(10) do
      SearchService.new(current_user: admin, current_account: account, search_type: 'Message', params: { q: 'proposta' })
                   .perform[:messages].to_a.map(&:content)
    end
  ensure
    Current.reset
  end

  # --- helpers ---------------------------------------------------------------------------------

  def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def timed(times)
    yield
    stats(Array.new(times) do
      started = clock
      yield
      clock - started
    end)
  end

  def stats(durations)
    sorted = durations.sort
    ms = ->(value) { (value * 1000).round(1) }
    { median_ms: ms.call(sorted[sorted.size / 2]), p95_ms: ms.call(sorted[(sorted.size * 0.95).ceil - 1]), max_ms: ms.call(sorted.last) }
  end

  def analyze
    %w[messages group_message_contents attachments conversations].each { |table| ActiveRecord::Base.connection.execute("ANALYZE #{table}") }
  end

  def table_sizes
    %w[messages group_message_contents attachments].to_h do |table|
      row = ActiveRecord::Base.connection.select_one(<<~SQL.squish)
        SELECT pg_relation_size('#{table}') AS heap, pg_indexes_size('#{table}') AS indexes,
               pg_total_relation_size('#{table}') AS total, (SELECT count(*) FROM #{table}) AS rows
      SQL
      [table, row.transform_values(&:to_i)]
    end
  end

  def diff(after, before)
    after.to_h do |table, values|
      [table, values.to_h { |key, value| [key, value - before[table][key]] }]
    end
  end

  def report(results)
    json = JSON.pretty_generate(results)
    File.write(ENV['OUT'], json) if ENV['OUT'].present?
    puts json
  end
end
# rubocop:enable Metrics/ClassLength, Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
# rubocop:enable Metrics/MethodLength, Metrics/ParameterLists, Rails/SkipsModelValidations

# A batch of history: what the phone sends after pairing, and what it answers a request
# with. Both arrive under the same event, discriminated by `kind`.
#
# Queued rather than filed here. A pairing dump is hundreds of slices, and on the
# connector's consumer each one held the shard for as long as it took to write, with every
# live event of every session on the shard behind it. Each slice becomes a
# Whatsapp::Session::HistoryImportJob, which takes an import slot and the chat lock before
# it writes, the way the Baileys import does. The connector already cuts the dump into one
# slice per chat, so nothing is regrouped on the way.
class Whatsapp::Session::Inbound::Handlers::HistorySync < Whatsapp::Session::Inbound::Handlers::Base
  def perform
    return :ignored unless capability?(:history_sync)
    # `chats` and `labels` are the provider's own CRM objects and the account's WhatsApp
    # labels. Only messages are imported, and a kind this layer does not know is dropped
    # rather than guessed at.
    return :ignored unless payload.kind == 'messages'

    return :ignored if system_chat?
    return :ignored if messages.empty? && exhausted.nil?

    queue_import
    :handled
  end

  private

  def queue_import
    watermark = inbound::Coverage.watermark(inbox)
    kept, dropped = split_by_window(watermark)
    remember_anchor(dropped)
    seen = group_seen(dropped)
    return if kept.empty? && seen.empty? && !filing.key?(:exhausted)

    enqueue(kept, watermark, **filing, **seen)
  end

  # Registered as pending before it can run, never after: a worker can pick a slice up the
  # moment it is enqueued, and a `finished` that lands before the registration would leave
  # a job that is already done holding every deferred event of the inbox for a day.
  def enqueue(kept, watermark, **filing)
    importer = Whatsapp::Session::HistoryImportJob
    job = importer.new(inbox, kept, watermark, requested?, **filing)
    importer.queued(inbox, job.job_id)
    importer.finished(inbox, job.job_id) unless job.enqueue
  rescue StandardError
    importer.finished(inbox, job.job_id) if job
    raise
  end

  def data = @data ||= payload.data.to_h.stringify_keys

  # What of the slice is worth a job (Whatsapp::Session::HistoryWindow): on standing consent,
  # the archive older than the window is not queued. The gap is always kept, and anything
  # else goes through whole for the importer to decide as before. What the window leaves
  # out is remembered the way the importer remembers a dropped archive (HistoryAnchors), so
  # a later request for the chat pages back from where it ended.
  def split_by_window(watermark)
    cutoff = window_cutoff
    return [messages, []] if cutoff.nil?

    gap_start = Whatsapp::Session::HistoryWindow.gap_start(inbox, watermark)
    messages.partition do |raw|
      Whatsapp::Session::HistoryWindow.keep?(model::InboundMessage.from_h(raw).sent_at, watermark: gap_start, cutoff: cutoff)
    end
  end

  # Only a pairing dump filed on standing consent is cut, and only when the provider says it
  # is one. The connector's contract counts `recent` as part of that dump. It is also what
  # brings back an outage, and live traffic can resume before it lands and move the coverage
  # past the messages it carries, so it is cut only when the pairing it came with is known
  # (PairingFrontier). An answer to a request asked for the older messages themselves. An
  # untyped slice (Uazapi) cannot be told from the answer to a press, so it is not cut.
  PAIRING_SYNCS = %w[bootstrap recent full].freeze

  def window_cutoff
    return @window_cutoff if defined?(@window_cutoff)

    @window_cutoff = (Whatsapp::Session::HistoryWindow.cutoff(channel) if cut_by_window?)
  end

  def cut_by_window?
    return false unless requested? && PAIRING_SYNCS.include?(data['sync']) && channel.provider_service.try(:history_sync?)

    data['sync'] != 'recent' || Whatsapp::Session::PairingFrontier.known?(inbox)
  end

  # The newest the inbox does not have: a dump repeats what was received before an outage, and
  # paging back from one of those only brings the others.
  def remember_anchor(dropped)
    return if dropped.empty?

    stored = inbox.messages.where(source_id: dropped.map { |raw| message_id(raw) }).pluck(:source_id).to_set
    newest = newest_of(dropped.reject { |raw| stored.include?(message_id(raw)) })
    Whatsapp::Session::HistoryAnchors.remember(inbox, newest) if newest
  end

  # The import of a group's archive is also what registers the group on the inbox, so the
  # Groups tab can list it to be shown, and what names it. So the job of a group the window cut
  # says when the group last spoke in what was cut, and the importer registers it without
  # filing any of it.
  def group_seen(dropped)
    newest = newest_of(dropped)
    return {} unless newest&.group?

    { group_seen: { chat: newest.chat.to_h, timestamp: newest.timestamp } }
  end

  def message_id(raw) = model::InboundMessage.from_h(raw).id

  def newest_of(dropped)
    dropped.map { |raw| model::InboundMessage.from_h(raw) }.max_by { |message| message.timestamp.to_i }
  end

  # WhatsApp's own account (0@s.whatsapp.net), which files years of notices in a dump. It is
  # nobody to talk to, and +0 is not a number a contact can hold, so every slice of it failed
  # the phone validation. The Baileys import drops it for the same reason (SYSTEM_JID).
  SYSTEM_CHAT = { 'kind' => 'phone', 'id' => '0' }.freeze

  def system_chat? = data['chat'].to_h.stringify_keys.slice('kind', 'id') == SYSTEM_CHAT

  # The slice as the wire carried it: the job rehydrates each message into the same
  # InboundMessage the live path reads.
  def messages = @messages ||= Array(data['messages'])

  # Only the connector types the slice. `on_demand` exists only as the answer to a request
  # somebody made from a thread, which makes it both asked for and watched.
  def on_demand? = data['sync'] == 'on_demand'

  # The chat the phone has nothing older for. Said on the last slice of an answer, which
  # can be empty: then it is the whole message.
  def exhausted
    return unless ActiveModel::Type::Boolean.new.cast(data['exhausted'])

    chat = data['chat']
    chat.present? ? model::Address.from_h(chat) : nil
  end

  # Left off when there is nothing to say, so a job queued by this build stays readable by
  # the build before it for everything but what this build added.
  def filing
    @filing ||= build_filing
  end

  def build_filing
    filing = { announce: on_demand?, identity: Whatsapp::Session::HistoryImportJob.identity(channel) }
    filing[:group_name] = data['name'] if data['name'].present?
    # Only with the archive it closes: marking a chat finished on a dump whose archive was
    # dropped would take the button away from the only way left to fetch that archive. A dump
    # the window cuts is such a dump, whether this slice or an earlier one lost the archive.
    filing[:exhausted] = exhausted.to_h if exhausted && requested? && window_cutoff.nil?
    filing
  end

  # Whether anybody asked, which decides how much of the pile is kept rather than whether
  # any of it is. The answer to a request says so itself when the provider types it. The
  # setting is standing consent given on the inbox; the window is one person having
  # pressed the button. None of them means the phone is offering its history
  # unprompted, and then the importer files only what arrived while the session was down.
  #
  # That last case is the whole reason this no longer refuses outright. WhatsApp has no way
  # to ask for messages *after* a point: the on-demand request only walks backwards, and
  # the phone's own account of what was missed arrives on its own after a pairing. Refusing
  # it threw away the only copy of the weekend.
  #
  # The window is only for a provider that does not type its slices. One that does says
  # which slice answers a request, and a window opened for one chat would otherwise pass
  # every other chat's archive in a dump that happened to be arriving at the same time.
  # Asked once: the answer opens the backfill window as a side effect.
  def requested?
    return @requested if defined?(@requested)

    @requested = asked_for?
  end

  def asked_for?
    return true if on_demand?
    return true if channel.provider_service.try(:history_sync?)
    return false if data['sync'].present?
    return false unless Whatsapp::Session::HistoryBackfill.pending?(channel)

    # Held open for as long as the answer keeps coming: a dump arrives in several frames,
    # and a window closing between two of them would drop the tail of the import it
    # authorised in the first place.
    Whatsapp::Session::HistoryBackfill.open!(channel)
    true
  end
end

# Two of the account's native inboxes, X and Y, in the same WhatsApp group, each delivering what its own
# number received, and the two copies of a photo sent in HD (Whatsapp::Session::Inbound::HdPair). A file's bytes
# say which copy it came with.
RSpec.shared_context 'with HD copies delivered to two inboxes of a group' do
  let(:model) { Whatsapp::Session::Model }
  let(:account) { create(:account) }
  let(:channels) do
    %w[+5541900000001 +5541900000002].map do |number|
      create(:channel_whatsapp, account: account, phone_number: number, provider: 'native', validate_provider_config: false, sync_templates: false)
    end
  end
  let(:group) { model::Address.group('120363041234567890') }
  let(:ana) { model::Party.new(phone: '5541999990000', lid: '182736451928374', push_name: 'Ana Souza') }
  let(:bruno) { model::Party.new(phone: '5541988880000', lid: '282736451928374', push_name: 'Bruno Lima') }
  let(:number_x) { model::Party.new(phone: '5541900000001', lid: nil, push_name: 'X') }
  let(:standard) { photo('3EB0SD') }
  let(:hd) { hd_of(standard) }
  let(:unavailable) { [] }
  let(:during_download) { {} }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    allow(Whatsapp::Groups::DescribeJob).to receive(:perform_later)
    backend = Whatsapp::Session::Backends::Fake.new(channel_x)
    allow(Whatsapp::Session::Registry).to receive_messages(backend_for: backend, capabilities_for: %w[groups])
    allow(backend).to receive(:download_media) do |command|
      downloaded << command.message_id
      raise Whatsapp::Session::Errors::MediaUnavailable, 'gone' if unavailable.include?(command.message_id)

      during_download.delete(command.message_id)&.call
      model::MediaPayload.new(io: StringIO.new("file of #{command.message_id}"), mime: 'image/jpeg')
    end
    join_group(group)
  end

  def channel_x = channels.first
  def channel_y = channels.last
  def inbox_x = channel_x.inbox
  def inbox_y = channel_y.inbox

  # The id of every message a file was asked for by.
  def downloaded = @downloaded ||= []

  def join_group(chat)
    channels.each do |channel|
      seen = model::InboundMessage.new(id: "SEEN#{chat.id}", chat: chat, sender: ana, from_me: false, timestamp: now,
                                       content: model::Content::Text.new(body: 'oi'))
      dispatch(channel, model::Events::MessageReceived.new(message: seen))
      Whatsapp::Groups::Enable.new(contact_inbox: channel.inbox.contact_inboxes.find_by!(source_id: chat.id)).perform
    end
  end

  def now = (1.minute.from_now.to_f * 1000).to_i

  def photo(id, sender: ana, chat: group, caption: nil, kind: 'image')
    ref = model::MediaRef.new(kind: 'connector_blob', id: id, mime: 'image/jpeg')
    model::InboundMessage.new(id: id, chat: chat, sender: sender, from_me: false, timestamp: now,
                              content: model::Content::Media.new(kind: kind, mime: 'image/jpeg', caption: caption, ref: ref))
  end

  def hd_of(message, id: "#{message.id}HD", **attributes)
    message.with(id: id, association: model::Association.new(kind: 'hd_copy', parent_id: message.id), **attributes)
  end

  def from_x(channel, message) = message.with(sender: number_x, from_me: channel == channel_x)
  def without_file(message) = message.with(content: message.content.with(ref: nil))

  def dispatch(channel, payload)
    Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(payload))
  end

  def receive_message(channel, message) = dispatch(channel, model::Events::MessageReceived.new(message: message))

  def fetch_files(&) = perform_enqueued_jobs(only: Whatsapp::Session::MediaFetchJob, &)

  def deliver(channel, *messages)
    messages.each { |message| fetch_files { receive_message(channel, message) } }
  end

  def media_failed(channel, id)
    dispatch(channel, model::Events::MediaDownloadFailed.new(chat: group, message_id: id, reason: 'media_off_cdn', recoverable: false))
  end

  def rows(inbox) = inbox.messages.where.not(message_type: :activity).where.not('source_id LIKE ?', 'SEEN%').reorder(:id).to_a
  def files(row) = Message.find(row.id).attachments.map { |attachment| attachment.file.download }

  def shown(inbox) = rows(inbox).map { |row| files(row) }

  def fetches
    enqueued_jobs.select { |job| job['job_class'] == 'Whatsapp::Session::MediaFetchJob' }
  end

  def run_fetch(job) = Whatsapp::Session::MediaFetchJob.perform_now(*ActiveJob::Arguments.deserialize(job['arguments']))

  def updates
    updated = []
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original
    allow(Rails.configuration.dispatcher).to receive(:dispatch).with(Events::Types::MESSAGE_UPDATED, any_args) do |*, payload|
      updated << payload[:message].id
    end
    yield
    updated
  end
end

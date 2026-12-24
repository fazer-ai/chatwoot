require 'rails_helper'

# A photo or video sent in HD, off the frame the connector ships: two messages on the wire, one
# in the conversation, whichever copy arrives first.
RSpec.describe Whatsapp::Session::Inbound::Handlers::MessageReceived do
  let(:channel) { create(:channel_whatsapp, provider: 'native', validate_provider_config: false, sync_templates: false) }
  let(:inbox) { channel.inbox }
  let(:backend) { Whatsapp::Session::Backends::Fake.new(channel) }
  let(:model) { Whatsapp::Session::Model }

  let(:hd_frame) { Whatsapp::SessionContract.fixture('events', 'message_received_hd_copy').dig('payload', 'message') }
  let(:hd_copy) { model::InboundMessage.from_h(hd_frame) }
  let(:hd_id) { hd_copy.id }
  let(:standard_id) { hd_copy.association.parent_id }
  let(:standard_copy) { hd_copy.with(id: standard_id, association: nil) }
  let(:unavailable) { [] }
  let(:during_download) { {} }

  before do
    allow(Whatsapp::Session::Registry).to receive(:backend_for).and_return(backend)
    allow(backend).to receive(:download_media) do |command|
      backend.commands << command
      raise Whatsapp::Session::Errors::MediaUnavailable, 'gone' if unavailable.include?(command.message_id)

      during_download[command.message_id]&.call
      model::MediaPayload.new(io: StringIO.new("file of #{command.message_id}"), mime: command.ref&.mime || 'image/jpeg')
    end
  end

  def dispatch(payload)
    Whatsapp::Session::Inbound::Dispatcher.dispatch(channel, model::Event.build(payload))
  end

  def receive_message(*messages)
    messages.map { |message| dispatch(model::Events::MessageReceived.new(message: message)) }
  end

  def fetch_files(&)
    perform_enqueued_jobs(only: Whatsapp::Session::MediaFetchJob, &)
  end

  def deliver(*messages)
    messages.each { |message| fetch_files { receive_message(message) } }
  end

  def media_failed(id, recoverable: false)
    dispatch(model::Events::MediaDownloadFailed.new(chat: hd_copy.chat, message_id: id, reason: 'media_off_cdn', recoverable: recoverable))
  end

  def without_file(message)
    message.with(content: message.content.with(ref: nil))
  end

  def file_of(message)
    message.reload.attachments.sole.file.download
  end

  def fetches
    enqueued_jobs.select { |job| job['job_class'] == 'Whatsapp::Session::MediaFetchJob' }
  end

  def run_fetch(job)
    Whatsapp::Session::MediaFetchJob.perform_now(*ActiveJob::Arguments.deserialize(job['arguments']))
  end

  [['image', false], ['image', true], ['video', false], ['video', true]].each do |kind, from_me|
    context "with #{kind == 'image' ? 'a photo' : 'a video'} #{from_me ? 'sent from the phone' : 'received'}" do
      let(:hd_copy) do
        message = model::InboundMessage.from_h(hd_frame)
        message.with(from_me: from_me, sender: (message.sender unless from_me), content: message.content.with(kind: kind))
      end

      it 'puts the HD file on the message the standard copy wrote' do
        deliver(standard_copy)
        message = inbox.messages.sole
        attachment = message.attachments.sole

        deliver(hd_copy)

        expect(inbox.messages.sole).to have_attributes(id: message.id, source_id: standard_id, message_type: from_me ? 'outgoing' : 'incoming')
        expect(file_of(message)).to eq("file of #{hd_id}")
        expect(message.attachments.sole).to have_attributes(id: attachment.id, file_type: kind)
      end

      it 'joins the standard copy to the message the HD copy wrote' do
        deliver(hd_copy, standard_copy)

        expect(inbox.messages.sole.source_id).to eq(hd_id)
        expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
      end
    end
  end

  it 'takes nothing back on WhatsApp when the copies of a photo sent from the phone join' do
    sent = [standard_copy, hd_copy].map { |copy| copy.with(from_me: true, sender: nil) }

    expect { receive_message(*sent) }.not_to have_enqueued_job(Messages::DeleteOnChannelJob)
  end

  it 'neither reopens the conversation nor files the second copy in another one' do
    deliver(standard_copy)
    inbox.conversations.sole.resolved!

    deliver(hd_copy)

    expect(inbox.conversations.sole).to be_resolved
  end

  it 'takes from the standard copy the caption and the quote the HD copy came without' do
    deliver(hd_copy.with(id: 'QUOTED', association: nil))
    captioned = standard_copy.with(content: standard_copy.content.with(caption: 'olha isso'), quoted_id: 'QUOTED')

    deliver(hd_copy, captioned)

    message = inbox.messages.find_by(source_id: hd_id)
    expect(message.content).to eq('olha isso')
    expect(message.in_reply_to).to eq(inbox.messages.find_by(source_id: 'QUOTED').id)
  end

  it 'does not put back a caption an edit took away' do
    captioned = standard_copy.with(content: standard_copy.content.with(caption: 'olha isso'))
    deliver(hd_copy, captioned)
    inbox.messages.sole.update!(content: '', is_edited: true)

    deliver(captioned)

    expect(inbox.messages.sole.content).to be_blank
  end

  describe 'the two downloads' do
    it 'keeps the HD file when the standard one lands last' do
      receive_message(standard_copy, hd_copy)
      standard_fetch, hd_fetch = fetches

      run_fetch(hd_fetch)
      run_fetch(standard_fetch)

      expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
    end

    # The standard copy joins a row whose HD file is still on its way.
    it 'replaces the standard file that filled in for an HD one still downloading' do
      receive_message(hd_copy, standard_copy)
      hd_fetch, standard_fetch = fetches

      run_fetch(standard_fetch)
      expect(file_of(inbox.messages.sole)).to eq("file of #{standard_id}")

      run_fetch(hd_fetch)
      expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
    end

    it 'keeps the HD file that landed while the standard one was downloading' do
      receive_message(standard_copy, hd_copy)
      standard_fetch, hd_fetch = fetches
      during_download[standard_id] = -> { run_fetch(hd_fetch) }

      run_fetch(standard_fetch)

      expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
    end

    it 'asks for each file by the id of the copy that carried it' do
      deliver(standard_copy, hd_copy)

      expect(backend.commands.map { |command| [command.message_id, command.ref.id] })
        .to eq([[standard_id, standard_copy.content.ref.id], [hd_id, hd_copy.content.ref.id]])
    end

    it 'does not download again a copy delivered again' do
      deliver(standard_copy, hd_copy)

      expect { receive_message(standard_copy, hd_copy) }.not_to have_enqueued_job(Whatsapp::Session::MediaFetchJob)
      expect(inbox.messages.count).to eq(1)
    end

    it 'keeps the standard file, and the HD one to be tried again, when storing it fails' do
      deliver(standard_copy)
      receive_message(hd_copy)
      hd_fetch = fetches.sole
      allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(Errno::ENOSPC)

      expect { run_fetch(hd_fetch) }.to raise_error(Errno::ENOSPC)
      expect(file_of(inbox.messages.sole)).to eq("file of #{standard_id}")

      allow(ActiveStorage::Blob.service).to receive(:upload).and_call_original
      run_fetch(hd_fetch)
      expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
    end

    it 'gives no file back to a message deleted while it downloaded' do
      receive_message(standard_copy, hd_copy)
      message = inbox.messages.sole
      message.update!(content_attributes: message.content_attributes.merge('deleted' => true))

      fetches.each { |job| run_fetch(job) }

      expect(message.reload.attachments).to be_empty
    end
  end

  describe 'a copy whose file is missing' do
    it 'leaves the standard file when the HD one cannot be downloaded' do
      unavailable << hd_id

      deliver(standard_copy, hd_copy)

      expect(file_of(inbox.messages.sole)).to eq("file of #{standard_id}")
      expect(inbox.messages.sole.is_unsupported).to be_blank
    end

    it 'shows the standard file on a message whose HD one was given up on' do
      unavailable << hd_id
      deliver(hd_copy)
      expect(inbox.messages.sole.is_unsupported).to be(true)

      deliver(standard_copy)

      expect(file_of(inbox.messages.sole)).to eq("file of #{standard_id}")
      expect(inbox.messages.sole.is_unsupported).to be_blank
    end

    it 'leaves it to the standard copy to say the message has no file' do
      unavailable << hd_id
      receive_message(without_file(standard_copy), hd_copy)

      fetches.each { |job| run_fetch(job) }
      expect(inbox.messages.sole.is_unsupported).to be_blank

      media_failed(standard_id)
      expect(inbox.messages.sole.is_unsupported).to be(true)
    end

    it 'does not mark a message whose standard file is still on its way when the HD one is given up on' do
      unavailable << hd_id
      receive_message(standard_copy, hd_copy)
      standard_fetch, hd_fetch = fetches

      run_fetch(hd_fetch)
      run_fetch(standard_fetch)

      expect(file_of(inbox.messages.sole)).to eq("file of #{standard_id}")
      expect(inbox.messages.sole.is_unsupported).to be_blank
    end

    it 'does not mark the message when the HD copy came without a file it can recover' do
      deliver(standard_copy, without_file(hd_copy))

      expect(media_failed(hd_id)).to eq(:ignored)
      expect(inbox.messages.sole.is_unsupported).to be_blank
    end

    it 'does not mark the message the standard file filled in' do
      deliver(without_file(hd_copy), standard_copy)

      expect(media_failed(hd_id)).to eq(:ignored)
      expect(inbox.messages.sole.is_unsupported).to be_blank
    end

    it 'asks for the HD file under its own id when the phone may still have it' do
      deliver(standard_copy, without_file(hd_copy))

      fetch_files { media_failed(hd_id, recoverable: true) }

      expect(backend.commands.last).to have_attributes(message_id: hd_id, ref: nil)
      expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
    end

    it 'unmarks a message whose standard file was already lost' do
      deliver(without_file(standard_copy))
      media_failed(standard_id)

      deliver(hd_copy)

      expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
      expect(inbox.messages.sole.is_unsupported).to be_blank
    end
  end

  # The connector publishes a message it could not decrypt in time without its content, and then
  # again under the same id once it can.
  it 'joins the standard copy to an HD one that was first published as unreadable' do
    deliver(hd_copy.with(association: nil, content: model::Content::Unsupported.new(reason: 'undecryptable')), hd_copy, standard_copy)

    expect(inbox.messages.sole.source_id).to eq(hd_id)
    expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
  end

  describe 'a history slice with both copies' do
    def import(*messages)
      fetch_files do
        Whatsapp::Session::Inbound::HistoryImporter.new(channel: channel, messages: messages).perform
      end
    end

    [true, false].each do |standard_first|
      it "adds nothing to the pair joined live, the #{standard_first ? 'standard' : 'HD'} one first" do
        copies = standard_first ? [standard_copy, hd_copy] : [hd_copy, standard_copy]
        deliver(*copies)

        import(standard_copy, hd_copy)

        expect(inbox.messages.sole.source_id).to eq(copies.first.id)
        expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
      end
    end

    it 'takes back with the message a standard copy only the history brought' do
      sent = [standard_copy, hd_copy].map { |copy| copy.with(from_me: true, sender: nil) }
      deliver(sent.last)
      import(sent.first)

      Whatsapp::Session::Facade.new(channel).delete_message('5541999990000', inbox.messages.sole)

      expect(backend.commands_of('message.revoke').map(&:target_id)).to eq([hd_id, standard_id])
    end

    it 'files a message only another chat claimed as its standard copy' do
      deliver(hd_copy)

      import(standard_copy.with(chat: model::Address.phone('5541988887777'), sender: model::Party.new(phone: '5541988887777')))

      expect(inbox.messages.pluck(:source_id)).to contain_exactly(hd_id, standard_id)
    end
  end

  # WhatsApp goes on naming either copy.
  [true, false].each do |standard_first|
    context "with an event under the id of the copy that was not kept, the #{standard_first ? 'HD' : 'standard'} one" do
      let(:order) { standard_first ? [standard_copy, hd_copy] : [hd_copy, standard_copy] }
      let(:message) { inbox.messages.order(:id).first }
      let(:reaction) do
        model::Events::MessageReaction.new(id: 'REACTION', chat: hd_copy.chat, sender: hd_copy.sender, target_id: order.last.id, emoji: '👍',
                                           timestamp: hd_copy.timestamp + 1000)
      end

      before { deliver(*order) }

      it 'edits the message' do
        dispatch(model::Events::MessageEdited.new(chat: hd_copy.chat, message_id: order.last.id, timestamp: 1_755_440_009_000,
                                                  content: model::Content::Text.new(body: 'legenda corrigida')))

        expect(message.reload.content).to eq('legenda corrigida')
      end

      it 'marks the message deleted by the contact' do
        dispatch(model::Events::MessageRevoked.new(chat: hd_copy.chat, sender: hd_copy.sender, message_id: order.last.id, by: 'contact'))

        expect(message.reload.deleted_by_contact).to be(true)
      end

      it 'puts the reaction on the message, and takes it back' do
        dispatch(reaction)
        stored = inbox.messages.find_by(source_id: 'REACTION')
        expect(stored.in_reply_to).to eq(message.id)

        dispatch(reaction.with(emoji: '', timestamp: hd_copy.timestamp + 2000))
        expect(stored.reload).to be_deleted
      end

      it 'links a reply to the message' do
        deliver(hd_copy.with(id: 'REPLY', association: nil, quoted_id: order.last.id, content: model::Content::Text.new(body: 'essa aqui')))

        expect(inbox.messages.find_by(source_id: 'REPLY').in_reply_to).to eq(message.id)
      end
    end

    it "deletes both copies on WhatsApp when an agent deletes the photo, the #{standard_first ? 'standard' : 'HD'} one first" do
      sent = [standard_copy, hd_copy].map { |copy| copy.with(from_me: true, sender: nil) }
      sent.reverse! unless standard_first
      deliver(*sent)
      message = inbox.messages.sole
      message.update!(content: 'deleted', content_attributes: { deleted: true })

      Whatsapp::Session::Facade.new(channel).delete_message('5541999990000', message)

      expect(backend.commands_of('message.revoke').map(&:target_id)).to eq(sent.map(&:id))
    end

    it "takes back the #{standard_first ? 'HD' : 'standard'} copy that arrives after an agent deleted the photo, once" do
      sent = [standard_copy, hd_copy].map { |copy| copy.with(from_me: true, sender: nil) }
      sent.reverse! unless standard_first
      deliver(sent.first)
      inbox.messages.sole.update!(content: 'deleted', content_attributes: { deleted: true })

      perform_enqueued_jobs(only: Messages::DeleteOnChannelJob) { receive_message(sent.last) }
      expect(backend.commands_of('message.revoke').map(&:target_id)).to eq(sent.map(&:id))

      expect { receive_message(sent.last) }.not_to have_enqueued_job(Messages::DeleteOnChannelJob)
    end

    context "when Redis fails as the #{standard_first ? 'HD' : 'standard'} copy joins a photo sent from the phone" do
      let(:sent) do
        copies = [standard_copy, hd_copy].map { |copy| copy.with(from_me: true, sender: nil) }
        standard_first ? copies : copies.reverse
      end

      before { deliver(sent.first) }

      def delete_as_agent
        message = inbox.messages.sole
        message.update!(content: 'deleted', content_attributes: { deleted: true })
        Messages::DeleteOnChannelJob.perform_now(message.id)
      end

      def fail_once(receiver, method, error, *)
        down = true
        allow(receiver).to receive(method).and_call_original
        allow(receiver).to receive(method).with(*).and_wrap_original do |original, *given, **options|
          next original.call(*given, **options) unless down

          down = false
          raise error
        end
      end

      def lose_redis_then_redeliver(error)
        expect { receive_message(sent.last) }.to raise_error(error)
        # A lock Redis was gone for runs out on its own.
        Redis::Alfred.delete(Whatsapp::Session::Inbound::Locks.message_key(inbox, sent.last.id))
        receive_message(sent.last)
        perform_enqueued_jobs(only: Messages::DeleteOnChannelJob)
      end

      def revoked
        backend.commands_of('message.revoke').map(&:target_id)
      end

      it 'takes the copy back when the event comes again, and only it' do
        delete_as_agent
        fail_once(Redis::Alfred, :expire, Redis::CannotConnectError, /HD_PAIR/, anything)
        lose_redis_then_redeliver(Redis::CannotConnectError)

        expect(revoked).to eq(sent.map(&:id))
        expect { receive_message(sent.last) }.not_to have_enqueued_job(Messages::DeleteOnChannelJob)
      end

      it 'takes the copy back when what failed was queueing the deletion' do
        delete_as_agent
        fail_once(Messages::DeleteOnChannelJob, :perform_later, RedisClient::CannotConnectError, inbox.messages.sole.id)
        lose_redis_then_redeliver(RedisClient::CannotConnectError)

        expect(revoked).to eq(sent.map(&:id))
      end

      it 'takes the copy back once when the deletion was already queued' do
        delete_as_agent
        fail_once(Redis::Alfred, :delete_if_equals, Redis::CannotConnectError, /MESSAGE_SOURCE_KEY/, anything)
        lose_redis_then_redeliver(Redis::CannotConnectError)

        expect(revoked).to eq(sent.map(&:id))
      end

      it 'takes the copy back when the agent deletes the photo while the copy joins' do
        message = inbox.messages.sole
        allow(Redis::Alfred).to receive(:expire).and_wrap_original do |original, key, ttl|
          Message.find(message.id).update!(content: 'deleted', content_attributes: { deleted: true }) if key.include?('HD_PAIR')
          original.call(key, ttl)
        end

        receive_message(sent.last)
        perform_enqueued_jobs(only: Messages::DeleteOnChannelJob)

        expect(revoked).to eq(sent.map(&:id))
      end

      it 'forgets what was taken back after as long as the pair itself' do
        delete_as_agent

        key = Whatsapp::Session::Inbound::HdPair.copies_key(inbox, sent.first.id)
        expect(Redis::Alfred.ttl(key)).to be_within(60).of(30.days.to_i)
      end

      it 'takes nothing back from a photo the agent did not delete' do
        fail_once(Redis::Alfred, :expire, Redis::CannotConnectError, /HD_PAIR/, anything)
        lose_redis_then_redeliver(Redis::CannotConnectError)

        expect(revoked).to be_empty
      end
    end

    it "takes back nothing the contact sent when the #{standard_first ? 'HD' : 'standard'} copy of a photo the agent deleted arrives" do
      copies = standard_first ? [standard_copy, hd_copy] : [hd_copy, standard_copy]
      deliver(copies.first)
      inbox.messages.sole.update!(content: 'deleted', content_attributes: { deleted: true })

      expect { receive_message(copies.last) }.not_to have_enqueued_job(Messages::DeleteOnChannelJob)
    end

    it "moves a photo sent from the phone forward on a receipt for the #{standard_first ? 'HD' : 'standard'} copy that was not kept" do
      sent = [standard_copy, hd_copy].map { |copy| copy.with(from_me: true, sender: nil) }
      sent.reverse! unless standard_first
      deliver(*sent)

      dispatch(model::Events::MessageReceipt.new(chat: hd_copy.chat, message_ids: [sent.last.id], type: 'read'))

      expect(inbox.messages.sole).to be_read
    end
  end

  describe 'messages that are not a pair' do
    let(:other_chat) { { chat: model::Address.phone('5541988887777'), sender: model::Party.new(phone: '5541988887777') } }

    it 'files the copy that names a message of the other side of the chat' do
      deliver(standard_copy, hd_copy.with(from_me: true, sender: nil))

      expect(inbox.messages.order(:id).map { |message| [message.message_type, file_of(message)] })
        .to eq([['incoming', "file of #{standard_id}"], ['outgoing', "file of #{hd_id}"]])
    end

    it 'files the copy that names a message of another chat, whichever arrives first' do
      deliver(standard_copy, hd_copy.with(**other_chat))
      deliver(hd_copy.with(id: 'HD2', association: hd_copy.association.with(parent_id: 'SD2'), **other_chat), standard_copy.with(id: 'SD2'))

      expect(inbox.messages.order(:id).map { |message| [message.source_id, file_of(message)] })
        .to eq([standard_id, hd_id, 'HD2', 'SD2'].map { |id| [id, "file of #{id}"] })
    end

    it 'goes on answering for a message by its own id after an HD copy of another chat named it' do
      deliver(hd_copy.with(**other_chat), standard_copy)

      deliver(hd_copy.with(id: 'REPLY', association: nil, quoted_id: standard_id, content: model::Content::Text.new(body: 'essa aqui')))

      expect(inbox.messages.find_by(source_id: 'REPLY').in_reply_to).to eq(inbox.messages.find_by(source_id: standard_id).id)
    end

    it 'files a document an HD copy named as its standard one' do
      deliver(hd_copy, standard_copy.with(content: standard_copy.content.with(kind: 'document', mime: 'application/pdf')))

      expect(inbox.messages.order(:id).pluck(:source_id)).to eq([hd_id, standard_id])
    end

    it 'files every item of an album' do
      items = %w[ITEM1 ITEM2].map do |id|
        standard_copy.with(id: id, association: model::Association.new(kind: 'album_item', parent_id: 'ALBUM'))
      end

      deliver(*items)

      expect(inbox.messages.order(:id).pluck(:source_id)).to eq(%w[ITEM1 ITEM2])
    end

    # The standard copy of an album photo sent in HD does carry an association: its album's.
    it 'joins the HD copy of an album item, whichever arrives first' do
      item = standard_copy.with(association: model::Association.new(kind: 'album_item', parent_id: 'ALBUM'))

      deliver(hd_copy, item)

      expect(file_of(inbox.messages.sole)).to eq("file of #{hd_id}")
    end
  end

  # Not joined yet: each copy goes on as a message of its own.
  describe 'where a pair is left alone' do
    include_context 'with groups kept by the inbox that sees them first'

    around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

    let(:group) { model::Address.group('120363041234567890') }

    before { allow(Contacts::SyncGroupJob).to receive(:perform_later) }

    [true, false].each do |standard_first|
      it "files both copies in a group, the #{standard_first ? 'standard' : 'HD'} one first" do
        copies = [standard_copy, hd_copy].map { |copy| copy.with(chat: group) }
        copies.reverse! unless standard_first

        deliver(*copies)

        messages = Message.where(source_id: [standard_id, hd_id]).order(:id)
        expect(messages.map { |message| [message.source_id, file_of(message)] }).to eq(copies.map { |copy| [copy.id, "file of #{copy.id}"] })
        expect(messages.map { |message| message.content_attributes.keys }.flatten).not_to include('hd_parent_id')

        receive_message(*copies)
        expect(Whatsapp::Session::Inbound::HdPair.surviving_id(inbox, standard_id)).to eq(standard_id)
      end
    end

    # A participant can name any id in a group, a 1:1 chat's included.
    it "does not let a group's event reach a 1:1 message through the copy that was not kept" do
      deliver(hd_copy, standard_copy)

      dispatch(model::Events::MessageEdited.new(chat: group, sender: hd_copy.sender, message_id: standard_id, timestamp: 1_755_440_009_000,
                                                content: model::Content::Text.new(body: 'de outro chat')))

      expect(inbox.messages.sole.content).to be_blank
    end

    it 'files the HD copy of a message the history import wrote' do
      deliver(standard_copy)
      message = inbox.messages.sole
      message.update!(content_attributes: message.content_attributes.merge('imported' => true))

      deliver(hd_copy)

      expect(inbox.messages.order(:id).map { |row| [row.source_id, file_of(row)] })
        .to eq([standard_id, hd_id].map { |id| [id, "file of #{id}"] })
    end
  end
end

require 'rails_helper'

describe Whatsapp::BaileysHandlers::MessagingHistorySet do
  include_context 'with groups kept by the inbox that sees them first'

  let(:webhook_verify_token) { 'valid_token' }
  let!(:whatsapp_channel) do
    create(:channel_whatsapp,
           provider: 'baileys',
           provider_config: { webhook_verify_token: webhook_verify_token },
           validate_provider_config: false,
           received_messages: false)
  end
  let(:inbox) { whatsapp_channel.inbox }

  def raw_message(id, jid, timestamp: 2.days.ago.to_i)
    {
      key: { id: id, remoteJid: jid, fromMe: false },
      messageTimestamp: timestamp,
      message: { conversation: "message #{id}" }
    }
  end

  def perform(data)
    params = { webhookVerifyToken: webhook_verify_token, event: 'messaging-history.set', data: data }
    Whatsapp::IncomingMessageBaileysService.new(inbox: inbox, params: params).perform
  end

  describe 'the syncType gate' do
    # RECENT is WhatsApp replaying what arrived while the device was offline, which is the
    # whole reason this provider still gets the feature.
    it 'files a dump that carries conversation' do
      expect do
        perform({ syncType: 3, messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })
      end.to have_enqueued_job(Whatsapp::Baileys::HistoryImportJob)
    end

    it 'drops the types that carry no message' do
      [1, 4, 5].each do |sync_type|
        expect do
          perform({ syncType: sync_type, messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })
        end.not_to have_enqueued_job(Whatsapp::Baileys::HistoryImportJob)
      end
    end

    it 'files a dump from a bridge that does not classify it' do
      expect do
        perform({ messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })
      end.to have_enqueued_job(Whatsapp::Baileys::HistoryImportJob)
    end
  end

  # The subject travels on the frame because the messages do not carry it, and it has to
  # survive the trip through the queue: an argument list is a serialization contract, and
  # the group would otherwise reach the importer nameless after a round trip that looked
  # fine in every unit test.
  it 'hands the worker what the groups in the dump are called' do
    group_jid = '120363000000000000@g.us'

    perform({ syncType: 3, messages: [raw_message('A', group_jid)],
              groupNames: { group_jid => 'Obra da casa' } })

    expect(Whatsapp::Baileys::HistoryImportJob).to have_been_enqueued.with(
      inbox, anything, anything, anything, hash_including(group_name: 'Obra da casa')
    )
  end

  # The same claim, made against the round trip rather than the call: the enqueue above
  # reads the arguments in memory, where a keyword that the queue mangles still looks right.
  it 'names the group once the worker has run' do
    group_jid = '120363000000000000@g.us'
    allow(Whatsapp::Providers::WhatsappBaileysService).to receive(:groups_enabled?).and_return(true)

    perform_enqueued_jobs(only: Whatsapp::Baileys::HistoryImportJob) do
      # ON_DEMAND, so the archive half is kept: this inbox never asked for standing consent
      # and the dump has no coverage to sit newer than.
      perform({ syncType: 6,
                messages: [raw_message('A', group_jid).deep_merge(key: { participant: '5511912345678@s.whatsapp.net' })],
                groupNames: { group_jid => 'Obra da casa' } })
    end

    # Filed in the account's system inbox, where a group's conversation is kept.
    expect(Message.where(account_id: inbox.account_id).find_by(source_id: 'A').conversation.contact.name).to eq('Obra da casa')
  end

  # One job per chat, so a chat locked by live traffic retries alone instead of holding up
  # the rest of the import.
  it 'hands each chat to its own worker' do
    expect do
      perform({ syncType: 3,
                messages: [
                  raw_message('A', '5511912345678@s.whatsapp.net'),
                  raw_message('B', '5511912345678@s.whatsapp.net'),
                  raw_message('C', '5511998887777@s.whatsapp.net')
                ] })
    end.to have_enqueued_job(Whatsapp::Baileys::HistoryImportJob).twice
  end

  # WhatsApp's own service-notice account. Baileys' jid filter only sees live traffic, so a
  # full sync replays years of these, and every one asks the legacy pipeline for a contact
  # whose phone number is `+0`. Measured on a real pairing: 79 rows, 8 dead jobs.
  it 'files nothing for the account no contact can be built from' do
    expect do
      perform({ syncType: 3,
                messages: [
                  raw_message('A', '0@s.whatsapp.net'),
                  raw_message('B', '5511912345678@s.whatsapp.net')
                ] })
    end.to have_enqueued_job(Whatsapp::Baileys::HistoryImportJob).once
  end

  describe 'whether anybody asked' do
    # The phone answering a question we put to it identifies its own answer, so no window
    # has to hold that fact across the round trip.
    it 'counts an on-demand answer as requested' do
      perform({ syncType: 6, messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })

      expect(Whatsapp::Baileys::HistoryImportJob).to have_been_enqueued.with(inbox, anything, anything, true, hash_including(announce: anything))
    end

    it 'counts standing consent on the inbox as requested' do
      whatsapp_channel.update!(provider_config: whatsapp_channel.provider_config.merge('history_sync' => true))

      perform({ syncType: 0, messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })

      expect(Whatsapp::Baileys::HistoryImportJob).to have_been_enqueued.with(inbox, anything, anything, true, hash_including(announce: anything))
    end

    it 'counts an open backfill window as requested, and holds it open for the next frame' do
      Whatsapp::Session::HistoryBackfill.open!(whatsapp_channel)

      perform({ syncType: 0, messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })

      expect(Whatsapp::Baileys::HistoryImportJob).to have_been_enqueued.with(inbox, anything, anything, true, hash_including(announce: anything))
      expect(Whatsapp::Session::HistoryBackfill.pending?(whatsapp_channel)).to be(true)
    end

    # The pairing dump nobody asked for. It is still handed over, because its gap half is
    # the only copy of what was missed; the importer is what keeps the archive out.
    it 'is unrequested when the phone volunteered it' do
      perform({ syncType: 0, messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })

      expect(Whatsapp::Baileys::HistoryImportJob).to have_been_enqueued.with(inbox, anything, anything, false, hash_including(announce: anything))
    end
  end

  # The archive volunteered on standing consent is cut at the inbox's window
  # (Whatsapp::Session::HistoryWindow) before anything is queued: the cost of a large
  # pairing is the number of batches as much as the rows.
  describe 'the window of the automatic import' do
    let(:jid) { '5511912345678@s.whatsapp.net' }

    def consent!(days = nil)
      config = whatsapp_channel.provider_config.merge('history_sync' => true)
      config['history_sync_days'] = days if days
      whatsapp_channel.update!(provider_config: config)
    end

    def queued_ids
      enqueued = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |job| job['job_class'] == 'Whatsapp::Baileys::HistoryImportJob' }
      enqueued.flat_map { |job| job['arguments'][1].map { |raw| raw.dig('key', 'id') } }
    end

    it 'queues only what is inside the window saved on the inbox' do
      consent!(3)

      perform({ syncType: 0, messages: [raw_message('NEW', jid, timestamp: 1.hour.ago.to_i),
                                        raw_message('MID', jid, timestamp: 2.days.ago.to_i),
                                        raw_message('OLD', jid, timestamp: 5.days.ago.to_i)] })

      expect(queued_ids).to contain_exactly('NEW', 'MID')
    end

    it 'holds an inbox that never saved a window to the default' do
      consent!
      past = (Whatsapp::Session::HistoryWindow::DEFAULT_DAYS + 2).days.ago.to_i

      perform({ syncType: 0, messages: [raw_message('NEW', jid, timestamp: 1.hour.ago.to_i), raw_message('OLD', jid, timestamp: past)] })

      expect(queued_ids).to contain_exactly('NEW')
    end

    it 'queues no job for a chat with nothing inside the window' do
      consent!(3)

      expect do
        perform({ syncType: 0, messages: [raw_message('OLD', jid, timestamp: 5.days.ago.to_i)] })
      end.not_to have_enqueued_job(Whatsapp::Baileys::HistoryImportJob)
    end

    # A thread whose dump the window cut whole has no message of its own to page back from.
    it 'leaves the chat it cut whole a place for the button to page back from' do
      consent!(3)
      perform({ syncType: 0, messages: [raw_message('OLD', jid, timestamp: 5.days.ago.to_i),
                                        raw_message('OLDER', jid, timestamp: 9.days.ago.to_i)] })
      contact = create(:contact, account: inbox.account, phone_number: '+5511912345678')
      create(:contact_inbox, inbox: inbox, contact: contact, source_id: '5511912345678')
      request = stub_request(:post, %r{/fetch-message-history\z})
                .with { |req| JSON.parse(req.body).dig('oldestMsgKey', 'id') == 'OLD' }
                .to_return(status: 200)

      expect(whatsapp_channel.provider_service.request_history(contact)).to be(true)
      expect(request).to have_been_requested
    ensure
      Redis::Alfred.delete(Whatsapp::Session::HistoryAnchors.key(inbox))
    end

    it 'never cuts the gap, whatever its age' do
      consent!(3)
      conversation = create(:conversation, inbox: inbox, account: inbox.account)
      create(:message, conversation: conversation, inbox: inbox, source_id: 'LIVE', created_at: 20.days.ago)

      perform({ syncType: 0, messages: [raw_message('GAP', jid, timestamp: 10.days.ago.to_i)] })

      expect(queued_ids).to contain_exactly('GAP')
    end

    it 'does not cut the answer to a request' do
      consent!(3)

      perform({ syncType: 6, messages: [raw_message('OLD', jid, timestamp: 30.days.ago.to_i)] })

      expect(queued_ids).to contain_exactly('OLD')
    end

    # The button was pressed for older messages; a press is not standing consent.
    it 'does not cut a pile the backfill button let in' do
      Whatsapp::Session::HistoryBackfill.open!(whatsapp_channel)

      perform({ syncType: 0, messages: [raw_message('OLD', jid, timestamp: 30.days.ago.to_i)] })

      expect(queued_ids).to contain_exactly('OLD')
    end

    it 'cuts the full sync the same way' do
      consent!(3)

      perform({ syncType: 2, messages: [raw_message('NEW', jid, timestamp: 1.hour.ago.to_i), raw_message('OLD', jid, timestamp: 5.days.ago.to_i)] })

      expect(queued_ids).to contain_exactly('NEW')
    end

    # RECENT is also what brings an outage back, and nothing says when one started.
    it 'does not cut the recent part when the pairing it came with is not known' do
      consent!(1)

      perform({ syncType: 3, messages: [raw_message('SATURDAY', jid, timestamp: 2.days.ago.to_i)] })

      expect(queued_ids).to contain_exactly('SATURDAY')
    end

    # RECENT comes with a pairing and carries old archive beside what the inbox missed (#1199).
    describe 'the recent part of a pairing' do
      before { consent!(3) }

      def connection(data)
        params = { webhookVerifyToken: webhook_verify_token, event: 'connection.update', data: data }
        Whatsapp::IncomingMessageBaileysService.new(inbox: Inbox.find(inbox.id), params: params).perform
      end

      def pair!(at)
        travel_to(at) do
          connection({ connection: 'close' })
          connection({ connection: 'connecting', qrDataUrl: 'data:image/png;base64,QR' })
          connection({ connection: 'open' })
        end
      end

      def live!(at)
        conversation = create(:conversation, inbox: inbox, account: inbox.account)
        create(:message, conversation: conversation, inbox: inbox, account: inbox.account, source_id: "LIVE#{at.to_i}", created_at: at)
      end

      def recent(sent, progress: 50)
        perform({ syncType: 3, progress: progress, messages: sent.map { |id, at| raw_message(id, jid, timestamp: at.to_i) } })
      end

      it 'is cut at the window on a first connection, though a live message came before it' do
        pair!(10.minutes.ago)
        live!(5.minutes.ago)

        recent({ 'NEW' => 1.day.ago, 'OLD' => 5.days.ago, 'ANCIENT' => Time.zone.local(2014, 6, 1) })

        expect(queued_ids).to contain_exactly('NEW')
      end

      it 'keeps an outage longer than the window after live traffic resumed, whatever the order of its parts' do
        live!(20.days.ago)
        pair!(10.minutes.ago)
        live!(5.minutes.ago)

        recent({ 'GAP3' => 1.day.ago }, progress: 100)
        recent({ 'GAP1' => 19.days.ago, 'OLD1' => 21.days.ago })
        recent({ 'GAP2' => 10.days.ago, 'OLD2' => 40.days.ago }, progress: 8)

        expect(queued_ids).to contain_exactly('GAP1', 'GAP2', 'GAP3')
      end

      it 'keeps the outage in the bootstrap and the full sync that land after live traffic too' do
        live!(20.days.ago)
        pair!(10.minutes.ago)
        live!(5.minutes.ago)

        [0, 2].each { |type| perform({ syncType: type, messages: [raw_message("GAP#{type}", jid, timestamp: 10.days.ago.to_i)] }) }

        expect(queued_ids).to contain_exactly('GAP0', 'GAP2')
      end

      it 'still looks back past a pairing that ended before its dump was delivered' do
        live!(20.days.ago)
        pair!(2.hours.ago)
        live!(1.hour.ago)
        recent({ 'PART' => 1.day.ago }, progress: 60)
        pair!(10.minutes.ago)

        recent({ 'GAP' => 10.days.ago, 'OLD' => 21.days.ago })

        expect(queued_ids).to contain_exactly('PART', 'GAP')
      end

      it 'keeps an outage that began after a first connection whose dump never came' do
        pair!(25.days.ago)
        live!(20.days.ago)
        pair!(10.minutes.ago)
        live!(5.minutes.ago)

        recent({ 'GAP' => 10.days.ago, 'OLD' => 22.days.ago })

        expect(queued_ids).to contain_exactly('GAP')
      end

      it 'keeps what came after a first connection that dropped before any live message' do
        pair!(12.days.ago)
        pair!(10.minutes.ago)
        live!(5.minutes.ago)

        recent({ 'GAP' => 10.days.ago, 'OLD' => 13.days.ago })

        expect(queued_ids).to contain_exactly('GAP')
      end

      # A plain reconnect brings no dump, so the first outage is still missing at the pairing.
      it 'keeps an outage that ended in a plain reconnect with live traffic, along with the next one' do
        live!(14.days.ago)
        travel_to(14.days.ago) { connection({ connection: 'open' }) }
        travel_to(14.days.ago) { connection({ connection: 'close' }) }
        travel_to(10.days.ago) { connection({ connection: 'open' }) }
        live!(10.days.ago)
        pair!(10.minutes.ago)
        live!(5.minutes.ago)

        recent({ 'GAP1' => 12.days.ago, 'GAP2' => 9.days.ago, 'OLD' => 40.days.ago })

        expect(queued_ids).to contain_exactly('GAP1', 'GAP2')
      end

      it 'keeps reading the same outage across a reconnect that is not a pairing' do
        live!(20.days.ago)
        pair!(2.hours.ago)
        live!(1.hour.ago)
        connection({ connection: 'reconnecting' })
        connection({ connection: 'open' })

        recent({ 'GAP' => 10.days.ago })

        expect(queued_ids).to contain_exactly('GAP')
      end

      # The slices are independent jobs, so the last one can be filed first.
      it 'keeps the rest of a dump whose last part was filed before another pairing started' do
        live!(20.days.ago)
        pair!(2.hours.ago)
        live!(1.hour.ago)
        recent({ 'END' => 1.day.ago }, progress: 100)
        pair!(10.minutes.ago)

        recent({ 'GAP' => 10.days.ago, 'OLD' => 21.days.ago }, progress: 40)

        expect(queued_ids).to contain_exactly('END', 'GAP')
      end

      it 'keeps the outage around a reply that failed during it and was sent again after the pairing' do
        live!(20.days.ago)
        failed = live!(5.days.ago)
        failed.update!(source_id: nil, message_type: :outgoing, status: :failed)
        pair!(10.minutes.ago)
        failed.update!(source_id: 'SENTAGAIN', status: :sent)

        recent({ 'GAP' => 10.days.ago })

        expect(queued_ids).to contain_exactly('GAP')
      end

      it 'leaves the button a place to page back from, and leaves it offered' do
        pair!(10.minutes.ago)
        allow(Whatsapp::Session::HistoryAnchors).to receive(:store)
        contact = create(:contact, account: inbox.account, phone_number: '+5511912345678')
        contact_inbox = create(:contact_inbox, inbox: inbox, contact: contact, source_id: '5511912345678')
        conversation = create(:conversation, inbox: inbox, account: inbox.account, contact: contact, contact_inbox: contact_inbox)

        perform({ syncType: 3, exhausted: [jid], messages: [raw_message('OLD', jid, timestamp: 5.days.ago.to_i)] })

        expect(Whatsapp::Session::HistoryAnchors).to have_received(:store).with(inbox, jid, hash_including(id: 'OLD'))
        expect(conversation.reload.additional_attributes['history_exhausted']).to be_nil
      end
    end

    it 'does not cut a dump from a bridge that does not type it' do
      consent!(3)

      perform({ messages: [raw_message('OLD', jid, timestamp: 5.days.ago.to_i)] })

      expect(queued_ids).to contain_exactly('OLD')
    end

    describe 'a group' do
      let(:group_id) { '120363000000001060' }
      let(:group_jid) { "#{group_id}@g.us" }
      let(:row) { inbox.contact_inboxes.find_by(source_id: group_id) }

      around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

      before { consent!(3) }

      after do
        Redis::Alfred.delete(Whatsapp::Session::HistoryAnchors.key(inbox))
        Redis::Alfred.delete(Whatsapp::Session::Inbound::ImportSlots::KEY)
      end

      def group_message(id, at, **extra)
        raw_message(id, group_jid, timestamp: at.to_i).deep_merge(key: { participant: jid }, **extra)
      end

      def import(messages, sync_type: 0)
        perform_enqueued_jobs(only: Whatsapp::Baileys::HistoryImportJob) do
          perform({ syncType: sync_type, messages: messages, groupNames: { group_jid => 'Obra da casa' } })
        end
      end

      def filed_ids = Message.where.not(source_id: nil).pluck(:source_id)

      it 'is cut where a chat is, in both pairing dumps' do
        [0, 2].each do |type|
          import([group_message("NEW#{type}", 1.day.ago), group_message("OLD#{type}", 5.days.ago),
                  group_message("ANCIENT#{type}", Time.zone.local(2014, 6, 1))], sync_type: type)
        end

        expect(filed_ids).to contain_exactly('NEW0', 'NEW2')
      end

      # The frames of one dump carry no order, and each can hold a slice of the same group.
      it 'is listed and named with nothing filed when every slice of it is older than the window' do
        import([group_message('B1', 40.days.ago), group_message('B2', 30.days.ago)])
        import([group_message('A1', 9.days.ago), group_message('A2', 5.days.ago)])
        import([group_message('C1', Time.zone.local(2014, 6, 1))])

        expect(filed_ids).to be_empty
        expect(Conversation.where(contact_id: row.contact_id)).to be_empty
        expect(row.contact.name).to eq('Obra da casa')
        expect(row.group_last_activity_at).to be_within(2.seconds).of(5.days.ago)
      end

      it 'keeps the gap, whatever its age' do
        conversation = create(:conversation, inbox: inbox, account: inbox.account)
        create(:message, conversation: conversation, inbox: inbox, source_id: 'LIVE', created_at: 20.days.ago)

        import([group_message('GAP', 10.days.ago), group_message('OLD', 40.days.ago)])

        expect(filed_ids).to contain_exactly('LIVE', 'GAP')
      end

      # A marker never became a message, so it never listed a group either.
      it 'is listed by its newest message, not by a marker' do
        import([group_message('MARKER', 5.days.ago, messageStubType: 27)])
        expect(row).to be_nil

        import([group_message('MARKER2', 5.days.ago, messageStubType: 27), group_message('REAL', 8.days.ago)])
        expect(inbox.contact_inboxes.find_by(source_id: group_id).group_last_activity_at).to be_within(2.seconds).of(8.days.ago)
      end

      # What is inside the window can be all markers, which file nothing and list nothing.
      it 'is listed when only markers are inside the window' do
        import([group_message('MARKER', 1.day.ago, messageStubType: 27), group_message('REAL', 8.days.ago)])

        expect(row.contact.name).to eq('Obra da casa')
        expect(filed_ids).to be_empty
      end

      it 'pages back from where the window ended' do
        import([group_message('OLD', 5.days.ago), group_message('OLDER', 9.days.ago)])
        request = stub_request(:post, %r{/fetch-message-history\z})
                  .with { |req| JSON.parse(req.body)['oldestMsgKey'].slice('id', 'remoteJid') == { 'id' => 'OLD', 'remoteJid' => group_jid } }
                  .to_return(status: 200)

        expect(whatsapp_channel.provider_service.request_history(row.contact)).to be(true)
        expect(request).to have_been_requested
      end
    end
  end

  # ON_DEMAND only ever answers a request we sent, and the only thing that sends one is an
  # operator pressing for older messages inside a thread. So the archive it carries lands
  # announced, or the press does nothing visible until the page is reloaded.
  describe 'whether anybody is watching it land' do
    it 'announces the answer to a press' do
      perform({ syncType: 6, messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })

      expect(Whatsapp::Baileys::HistoryImportJob)
        .to have_been_enqueued.with(inbox, anything, anything, anything, hash_including(announce: true))
    end

    # The pairing dump, which is a year of somebody else's conversations arriving at once
    # with nobody watching. Every type but ON_DEMAND takes this branch.
    it 'keeps a dump the phone volunteered silent' do
      perform({ syncType: 0, messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })

      expect(Whatsapp::Baileys::HistoryImportJob)
        .to have_been_enqueued.with(inbox, anything, anything, anything, hash_including(announce: false))
    end
  end

  # Read once, before any worker runs: they import in parallel, and a boundary read inside
  # them would be measured against what the workers that went first had already written.
  it 'decides the coverage boundary once, for the whole frame' do
    conversation = create(:conversation, inbox: inbox, account: inbox.account)
    stored = create(:message, conversation: conversation, inbox: inbox, source_id: 'OLD', created_at: 3.days.ago)

    perform({ syncType: 3,
              messages: [
                raw_message('A', '5511912345678@s.whatsapp.net'),
                raw_message('C', '5511998887777@s.whatsapp.net')
              ] })

    watermarks = enqueued_jobs.filter_map { |job| job['arguments'][2] if job['job_class'] == 'Whatsapp::Baileys::HistoryImportJob' }
    expect(watermarks.uniq.size).to eq(1)
    expect(Time.zone.parse(watermarks.first['value'])).to be_within(1.second).of(stored.created_at)
  end

  # The only way WhatsApp ever says a chat is finished, and it says it on the answer to a
  # request and nowhere else.
  describe 'the chat WhatsApp says is finished' do
    let(:contact) { create(:contact, account: inbox.account, phone_number: '+5511912345678') }
    let!(:contact_inbox) { create(:contact_inbox, inbox: inbox, contact: contact, source_id: '5511912345678') }
    let!(:conversation) { create(:conversation, inbox: inbox, contact: contact, contact_inbox: contact_inbox, account: inbox.account) }

    it 'records the answer on the thread' do
      perform({ syncType: 6, messages: [], exhausted: ['5511912345678@s.whatsapp.net'] })

      expect(conversation.reload.additional_attributes['history_exhausted']).to be(true)
    end

    # A request addressed to a LID comes back answered as `<phone>@s.whatsapp.net`, so the
    # domain the answer carries is not the one the request used.
    it 'matches the chat by id whichever domain the answer carries' do
      perform({ syncType: 6, messages: [], exhausted: ['5511912345678@lid'] })

      expect(conversation.reload.additional_attributes['history_exhausted']).to be(true)
    end

    # The case the equality match could not reach, and the one that actually happens: a row
    # keyed by the LID, answered by the phone. Consolidation re-keys a contact inbox to its
    # LID and the phone survives only on the contact, so the two ids are different strings
    # and stripping the domain does not bring them together.
    context 'when the row is keyed by the LID and the answer comes addressed by the phone' do
      let(:contact_inbox) { create(:contact_inbox, inbox: inbox, contact: contact, source_id: '199887766554433') }

      it 'still records the answer on the thread' do
        perform({ syncType: 6, messages: [], exhausted: ['5511912345678@s.whatsapp.net'] })

        expect(conversation.reload.additional_attributes['history_exhausted']).to be(true)
      end
    end

    # Brazilian and Argentinian numbers have two spellings, and which one a row carries
    # depends on who wrote it first.
    context 'when the row carries the other ninth-digit spelling' do
      let(:contact_inbox) { create(:contact_inbox, inbox: inbox, contact: contact, source_id: '551112345678') }

      it 'still records the answer on the thread' do
        perform({ syncType: 6, messages: [], exhausted: ['5511912345678@s.whatsapp.net'] })

        expect(conversation.reload.additional_attributes['history_exhausted']).to be(true)
      end
    end

    # What the window cut is what the button fetches.
    it 'leaves the thread alone on a dump the window cuts' do
      whatsapp_channel.update!(provider_config: whatsapp_channel.provider_config.merge('history_sync' => true))

      perform({ syncType: 0, messages: [], exhausted: ['5511912345678@s.whatsapp.net'] })

      expect(conversation.reload.additional_attributes).not_to have_key('history_exhausted')
    end

    it 'leaves the thread alone when no chat was flagged' do
      perform({ syncType: 6, messages: [raw_message('A', '5511912345678@s.whatsapp.net')] })

      expect(conversation.reload.additional_attributes).not_to have_key('history_exhausted')
    end

    it 'ignores a chat this inbox has no contact for' do
      expect do
        perform({ syncType: 6, messages: [], exhausted: ['5511900000000@s.whatsapp.net'] })
      end.not_to raise_error
    end
  end
end

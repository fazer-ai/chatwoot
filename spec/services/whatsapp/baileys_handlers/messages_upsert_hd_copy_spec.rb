require 'rails_helper'

# WhatsApp's "HD" quality sends a photo or video twice: the standard copy first, then the HD
# copy under its own message id, wrapped in associatedChildMessage and pointing back at the
# standard one through messageContextInfo.messageAssociation. The phone shows one message.
describe Whatsapp::BaileysHandlers::MessagesUpsert do
  include_context 'with groups owned by the inbox that sees them first'

  let(:webhook_verify_token) { 'valid_token' }
  let!(:whatsapp_channel) do
    create(:channel_whatsapp,
           provider: 'baileys',
           provider_config: { webhook_verify_token: webhook_verify_token },
           validate_provider_config: false,
           received_messages: false)
  end
  let(:inbox) { whatsapp_channel.inbox }
  let(:phone) { '5511912345678' }
  let(:lid) { '12345678' }
  let(:timestamp) { Time.current.to_i }

  before do
    stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
  end

  def deliver(*raw_messages)
    params = { webhookVerifyToken: webhook_verify_token, event: 'messages.upsert', data: { type: 'notify', messages: raw_messages } }
    Whatsapp::IncomingMessageBaileysService.new(inbox: inbox, params: params).perform
  end

  def key(id, from_me:)
    { id: id, remoteJid: "#{phone}@s.whatsapp.net", remoteJidAlt: "#{lid}@lid", fromMe: from_me, addressingMode: 'pn' }
  end

  def media_node(kind)
    kind == :video ? { videoMessage: { mimetype: 'video/mp4', url: 'https://example.com/v.mp4' } } : { imageMessage: { mimetype: 'image/jpeg', url: 'https://example.com/i.jpg' } }
  end

  def standard_copy(id, kind: :image, from_me: true)
    stub_request(:get, whatsapp_channel.media_url(id)).to_return(status: 200, body: "standard #{id}")
    { key: key(id, from_me: from_me), pushName: 'Gabriel', messageTimestamp: timestamp,
      message: { messageContextInfo: { deviceListMetadata: {} } }.merge(media_node(kind)) }
  end

  def hd_copy(id, parent_id, kind: :image, from_me: true, association: 'HD_IMAGE_DUAL_UPLOAD')
    stub_request(:get, whatsapp_channel.media_url(id)).to_return(status: 200, body: "hd #{id}")
    child = media_node(kind).merge(
      messageContextInfo: {
        messageAssociation: { associationType: association, parentMessageKey: key(parent_id, from_me: from_me) }
      }
    )
    { key: key(id, from_me: from_me), pushName: 'Gabriel', messageTimestamp: timestamp,
      message: { messageContextInfo: { deviceListMetadata: {} }, associatedChildMessage: { message: child } } }
  end

  def stored_bytes(message)
    message.reload.attachments.map { |attachment| attachment.file.download }
  end

  it 'keeps one message for a photo sent in HD from the phone, holding the HD file' do
    deliver(standard_copy('SD1'))
    expect { deliver(hd_copy('HD1', 'SD1')) }.not_to change(Message, :count)

    message = inbox.messages.find_by!(source_id: 'SD1')
    expect(stored_bytes(message)).to eq(['hd HD1'])
    expect(inbox.messages.where(source_id: 'HD1')).to be_empty
  end

  it 'keeps one message for an HD photo a contact sent' do
    deliver(standard_copy('SD2', from_me: false))
    expect { deliver(hd_copy('HD2', 'SD2', from_me: false)) }.not_to change(Message, :count)

    message = inbox.messages.find_by!(source_id: 'SD2')
    expect(message).to be_incoming
    expect(stored_bytes(message)).to eq(['hd HD2'])
  end

  it 'keeps one message for a video sent in HD' do
    deliver(standard_copy('SD3', kind: :video))
    expect { deliver(hd_copy('HD3', 'SD3', kind: :video, association: 'HD_VIDEO_DUAL_UPLOAD')) }.not_to change(Message, :count)

    message = inbox.messages.find_by!(source_id: 'SD3')
    expect(message.attachments.map(&:file_type)).to eq(['video'])
    expect(stored_bytes(message)).to eq(['hd HD3'])
  end

  # protobufjs serializes the enum by name, but a payload that kept the number is the same copy.
  it 'reads the association type given as its number' do
    deliver(standard_copy('SD4'))
    expect { deliver(hd_copy('HD4', 'SD4', association: 10)) }.not_to change(Message, :count)

    expect(stored_bytes(inbox.messages.find_by!(source_id: 'SD4'))).to eq(['hd HD4'])
  end

  it 'retries an HD copy whose standard one is not stored yet, then stores it as its own message' do
    hd = hd_copy('HD5', 'SD5')
    expect { deliver(hd) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
    expect(inbox.messages.where(source_id: %w[HD5 SD5])).to be_empty

    travel(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::WAIT_FOR_STANDARD_COPY + 1.second) do
      expect { deliver(hd) }.to change(inbox.messages, :count).by(1)
    end

    expect(stored_bytes(inbox.messages.find_by!(source_id: 'HD5'))).to eq(['hd HD5'])
  end

  it 'does not file a standard copy that arrives after its HD copy was stored on its own' do
    hd = hd_copy('HD14', 'SD14')
    expect { deliver(hd) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
    travel(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::WAIT_FOR_STANDARD_COPY + 1.second) { deliver(hd) }

    expect { deliver(standard_copy('SD14')) }.not_to change(Message, :count)
    expect(inbox.messages.where(source_id: 'SD14')).to be_empty
    expect(stored_bytes(inbox.messages.find_by!(source_id: 'HD14'))).to eq(['hd HD14'])
    expect(a_request(:get, whatsapp_channel.media_url('SD14'))).not_to have_been_made

    params = { webhookVerifyToken: webhook_verify_token, event: 'messages.update',
               data: [{ key: key('SD14', from_me: true), update: { status: 3 } }] }
    expect { Whatsapp::IncomingMessageBaileysService.new(inbox: inbox, params: params).perform }.not_to raise_error
  end

  # The note is left before the HD copy is filed, and filing can still stop short of a row.
  it 'files the standard copy when the HD copy that left a note was never stored' do
    key = format(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::HD_COPY_FILED_ALONE_KEY, inbox_id: inbox.id, source_id: 'SD16')
    Redis::Alfred.set(key, 'HD16', ex: 1.day)

    expect { deliver(standard_copy('SD16')) }.to change(inbox.messages, :count).by(1)
  end

  it 'gives a lone HD copy whose download failed the file of its late standard copy' do
    hd = hd_copy('HD17', 'SD17')
    stub_request(:get, whatsapp_channel.media_url('HD17')).to_return(status: 500)
    expect { deliver(hd) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
    travel(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::WAIT_FOR_STANDARD_COPY + 1.second) { deliver(hd) }
    expect(inbox.messages.find_by!(source_id: 'HD17').is_unsupported).to be(true)

    expect { deliver(standard_copy('SD17')) }.not_to change(Message, :count)

    message = inbox.messages.find_by!(source_id: 'HD17')
    expect(message.is_unsupported).to be(false)
    expect(stored_bytes(message)).to eq(['standard SD17'])
  end

  # A long video still downloading on its own job holds its processing marker.
  it 'keeps waiting past the first window while the standard copy is still being filed' do
    hd = hd_copy('HD18', 'SD18')
    expect { deliver(hd) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
    Redis::Alfred.set(format(Redis::RedisKeys::MESSAGE_SOURCE_KEY, id: "#{inbox.id}_SD18"), true, ex: 1.day)

    travel(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::WAIT_FOR_STANDARD_COPY + 1.second) do
      expect { deliver(hd) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
    end
    travel(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::WAIT_FOR_STANDARD_COPY_IN_PROGRESS + 1.second) do
      expect { deliver(hd) }.to change(inbox.messages, :count).by(1)
    end
  end

  it 'applies a receipt and a revoke under the HD id to the standard message' do
    deliver(standard_copy('SD19'))
    deliver(hd_copy('HD19', 'SD19'))
    standard = inbox.messages.find_by!(source_id: 'SD19')

    update = { webhookVerifyToken: webhook_verify_token, event: 'messages.update',
               data: [{ key: key('HD19', from_me: true), update: { status: 3 } }] }
    Whatsapp::IncomingMessageBaileysService.new(inbox: inbox, params: update).perform
    expect(standard.reload.status).to eq('delivered')

    revoke = { key: key('REVOKE19', from_me: true), messageTimestamp: timestamp,
               message: { protocolMessage: { type: 'REVOKE', key: key('HD19', from_me: true) } } }
    deliver(revoke)
    expect(standard.reload.content_attributes['deleted_by_contact']).to be(true)
  end

  it 'leaves the standard file and the HD copy retryable when storing the HD file fails' do
    deliver(standard_copy('SD20'))
    allow(ActiveStorage::Blob).to receive(:create_and_upload!).and_raise(Errno::ECONNRESET)

    expect { deliver(hd_copy('HD20', 'SD20')) }.to raise_error(Errno::ECONNRESET)

    standard = inbox.messages.find_by!(source_id: 'SD20')
    expect(stored_bytes(standard)).to eq(['standard SD20'])
    expect(standard.content_attributes).not_to have_key('hd_source_id')
  end

  it 'drops an HD copy from a blocked contact without waiting for its standard copy' do
    allow(Whatsapp::BlockedSender).to receive(:silenced?).and_return(true)

    expect { deliver(hd_copy('HD15', 'SD15', from_me: false)) }.not_to raise_error
    expect(inbox.messages.where(source_id: %w[HD15 SD15])).to be_empty
  end

  # Two workers picking up a backlog run the two jobs together, and the HD one can win the lock.
  it 'ends with the same single message when the HD copy is picked up first' do
    hd = hd_copy('HD9', 'SD9')
    expect { deliver(hd) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
    deliver(standard_copy('SD9'))
    expect { deliver(hd) }.not_to change(Message, :count)

    message = inbox.messages.find_by!(source_id: 'SD9')
    expect(stored_bytes(message)).to eq(['hd HD9'])
    expect(message.content_attributes['hd_source_id']).to eq('HD9')
    expect(inbox.messages.where(source_id: 'HD9')).to be_empty
  end

  it 'does not download a redelivered HD copy again' do
    deliver(standard_copy('SD10'))
    hd = hd_copy('HD10', 'SD10')
    deliver(hd)
    expect { deliver(hd) }.not_to change(Message, :count)

    expect(a_request(:get, whatsapp_channel.media_url('HD10'))).to have_been_made.once
  end

  it 'does not put a file back on a message an agent deleted' do
    deliver(standard_copy('SD11'))
    standard = inbox.messages.find_by!(source_id: 'SD11')
    standard.update!(content_attributes: standard.content_attributes.merge('deleted' => true))

    expect { deliver(hd_copy('HD11', 'SD11')) }.not_to change(Message, :count)

    expect(standard.reload.content_attributes).not_to have_key('hd_source_id')
    expect(stored_bytes(standard)).to eq(['standard SD11'])
  end

  it 'does not put a file back on a message deleted while the HD copy was downloading' do
    deliver(standard_copy('SD12'))
    standard = inbox.messages.find_by!(source_id: 'SD12')
    hd = hd_copy('HD12', 'SD12')
    stub_request(:get, whatsapp_channel.media_url('HD12')).to_return do
      Message.find(standard.id).update!(content_attributes: standard.content_attributes.merge('deleted' => true))
      { status: 200, body: 'hd HD12' }
    end

    deliver(hd)

    expect(standard.reload.content_attributes).not_to have_key('hd_source_id')
    expect(stored_bytes(standard)).to eq(['standard SD12'])
  end

  # Receipts and edits keep arriving under the HD copy's own id, which has no row.
  it 'acknowledges a status update for a merged HD copy' do
    deliver(standard_copy('SD13'))
    deliver(hd_copy('HD13', 'SD13'))
    params = { webhookVerifyToken: webhook_verify_token, event: 'messages.update',
               data: [{ key: key('HD13', from_me: true), update: { status: 3 } }] }

    expect { Whatsapp::IncomingMessageBaileysService.new(inbox: inbox, params: params).perform }.not_to raise_error
  end

  it 'tells the dashboard the standard message changed' do
    deliver(standard_copy('SD6'))
    allow(Rails.configuration.dispatcher).to receive(:dispatch).and_call_original

    deliver(hd_copy('HD6', 'SD6'))

    expect(Rails.configuration.dispatcher).to have_received(:dispatch)
      .with(Events::Types::MESSAGE_UPDATED, anything, hash_including(message: inbox.messages.find_by!(source_id: 'SD6')))
  end

  # An album item also points at a parent, the album marker, and is a photo of its own.
  it 'still files an album item as its own message even when its parent id is stored' do
    deliver(standard_copy('ALBUM-PARENT'))
    expect { deliver(hd_copy('ITEM1', 'ALBUM-PARENT', association: 'MEDIA_ALBUM')) }.to change(inbox.messages, :count).by(1)

    expect(stored_bytes(inbox.messages.find_by!(source_id: 'ALBUM-PARENT'))).to eq(['standard ALBUM-PARENT'])
    expect(stored_bytes(inbox.messages.find_by!(source_id: 'ITEM1'))).to eq(['hd ITEM1'])
  end

  it 'gives the standard message the HD file when its own download had failed' do
    standard = standard_copy('SD8')
    stub_request(:get, whatsapp_channel.media_url('SD8')).to_return(status: 500)
    deliver(standard)
    expect(inbox.messages.find_by!(source_id: 'SD8').is_unsupported).to be(true)

    expect { deliver(hd_copy('HD8', 'SD8')) }.not_to change(Message, :count)

    message = inbox.messages.find_by!(source_id: 'SD8')
    expect(message.is_unsupported).to be(false)
    expect(stored_bytes(message)).to eq(['hd HD8'])
  end

  it 'leaves the standard file in place when the HD download fails' do
    deliver(standard_copy('SD7'))
    hd = hd_copy('HD7', 'SD7')
    stub_request(:get, whatsapp_channel.media_url('HD7')).to_return(status: 500)

    expect { deliver(hd) }.not_to change(Message, :count)
    expect(stored_bytes(inbox.messages.find_by!(source_id: 'SD7'))).to eq(['standard SD7'])
  end

  # The phone shows the pair as one message, and a reaction or a quote can name either copy.
  # The copy that was not filed has no row, so it is looked up through the pair's note.
  describe 'replies and reactions naming the copy that was not filed' do
    def contact_reply(id, quoted_id)
      { key: key(id, from_me: false), pushName: 'Contato', messageTimestamp: timestamp,
        message: { extendedTextMessage: { text: 'essa foto?', contextInfo: { stanzaId: quoted_id } } } }
    end

    def contact_reaction(id, target_id, emoji: '👍')
      { key: key(id, from_me: false), pushName: 'Contato', messageTimestamp: timestamp,
        message: { reactionMessage: { key: key(target_id, from_me: true), text: emoji } } }
    end

    def file_hd_alone(hd_id, sd_id)
      hd = hd_copy(hd_id, sd_id)
      expect { deliver(hd) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
      travel(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::WAIT_FOR_STANDARD_COPY + 1.second) { deliver(hd) }
      deliver(standard_copy(sd_id))
      inbox.messages.find_by!(source_id: hd_id)
    end

    it 'quotes the standard message when the reply names the merged HD copy' do
      deliver(standard_copy('SD30'))
      deliver(hd_copy('HD30', 'SD30'))
      standard = inbox.messages.find_by!(source_id: 'SD30')

      deliver(contact_reply('R30', 'HD30'))

      reply = inbox.messages.find_by!(source_id: 'R30')
      expect(reply.content_attributes['in_reply_to_external_id']).to eq('SD30')
      expect(reply.content_attributes['in_reply_to']).to eq(standard.id)
    end

    it 'puts a reaction to the merged HD copy on the standard message' do
      deliver(standard_copy('SD31'))
      deliver(hd_copy('HD31', 'SD31'))

      deliver(contact_reaction('X31', 'HD31'))

      reaction = inbox.messages.find_by!(source_id: 'X31')
      expect(reaction.content_attributes['in_reply_to_external_id']).to eq('SD31')
      expect(reaction.content_attributes['in_reply_to']).to eq(inbox.messages.find_by!(source_id: 'SD31').id)
    end

    it 'does not open a new conversation for a reaction to the merged HD copy in a resolved thread' do
      deliver(standard_copy('SD32'))
      deliver(hd_copy('HD32', 'SD32'))
      conversation = inbox.messages.find_by!(source_id: 'SD32').conversation
      conversation.resolved!

      expect { deliver(contact_reaction('X32', 'HD32')) }.not_to change(inbox.conversations, :count)
      expect(inbox.messages.find_by!(source_id: 'X32').conversation).to eq(conversation)
    end

    it 'removes a reaction whose removal names the merged HD copy' do
      deliver(standard_copy('SD33'))
      deliver(hd_copy('HD33', 'SD33'))
      deliver(contact_reaction('X33', 'HD33'))

      expect { deliver(contact_reaction('X33B', 'HD33', emoji: '')) }.not_to change(Message, :count)

      expect(inbox.messages.find_by!(source_id: 'X33').content_attributes['deleted']).to be(true)
    end

    # Stored before replies and reactions were moved onto the surviving message.
    it 'removes a reaction stored under the HD id before the move' do
      deliver(standard_copy('SD34'))
      deliver(hd_copy('HD34', 'SD34'))
      deliver(contact_reaction('X34', 'HD34'))
      stored = inbox.messages.find_by!(source_id: 'X34')
      stored.update!(content_attributes: stored.content_attributes.merge('in_reply_to_external_id' => 'HD34'))

      deliver(contact_reaction('X34B', 'HD34', emoji: ''))

      expect(stored.reload.content_attributes['deleted']).to be(true)
    end

    it 'quotes and reacts to a lone HD message when the reply names its late standard copy' do
      hd_message = file_hd_alone('HD35', 'SD35')

      deliver(contact_reply('R35', 'SD35'))
      deliver(contact_reaction('X35', 'SD35'))

      expect(inbox.messages.find_by!(source_id: 'R35').content_attributes['in_reply_to']).to eq(hd_message.id)
      expect(inbox.messages.find_by!(source_id: 'X35').content_attributes['in_reply_to']).to eq(hd_message.id)

      deliver(contact_reaction('X35B', 'SD35', emoji: ''))
      expect(inbox.messages.find_by!(source_id: 'X35').content_attributes['deleted']).to be(true)
    end

    it 'keeps a reply to a message that is not part of a pair as it is' do
      deliver(standard_copy('SD36'))

      deliver(contact_reply('R36', 'SD36'))

      expect(inbox.messages.find_by!(source_id: 'R36').content_attributes['in_reply_to_external_id']).to eq('SD36')
    end
  end

  # The lone HD copy leaves its note before downloading its own file, so a standard copy that
  # turns up during a long download finds the note and no row yet.
  describe 'a standard copy arriving while its lone HD copy is still being filed' do
    let(:hd_marker) { format(Redis::RedisKeys::MESSAGE_SOURCE_KEY, id: "#{inbox.id}_HD40") }

    before do
      note = format(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::HD_COPY_FILED_ALONE_KEY, inbox_id: inbox.id, source_id: 'SD40')
      Redis::Alfred.set(note, 'HD40', ex: 1.day)
      Redis::Alfred.set(hd_marker, true, ex: 1.day)
    end

    it 'waits instead of filing a second message' do
      expect { deliver(standard_copy('SD40')) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
      expect(inbox.messages.where(source_id: 'SD40')).to be_empty
    end

    it 'is folded into the lone HD message once that is stored' do
      expect { deliver(standard_copy('SD40')) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
      Redis::Alfred.delete(hd_marker)
      hd = hd_copy('HD40', 'SD40')
      expect { deliver(hd) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)
      travel(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::WAIT_FOR_STANDARD_COPY + 1.second) do
        deliver(hd)
        expect { deliver(standard_copy('SD40')) }.not_to change(Message, :count)
      end

      expect(inbox.messages.where(source_id: 'SD40')).to be_empty
      expect(inbox.messages.where(source_id: 'HD40').count).to eq(1)
    end

    # A worker killed mid-download leaves its marker for a day.
    it 'files the standard copy after the bounded wait' do
      expect { deliver(standard_copy('SD40')) }.to raise_error(Whatsapp::Session::Inbound::Locks::Busy)

      travel(Whatsapp::BaileysHandlers::Concerns::HdCopyHandler::WAIT_FOR_STANDARD_COPY_IN_PROGRESS + 1.second) do
        expect { deliver(standard_copy('SD40')) }.to change(inbox.messages, :count).by(1)
      end
    end
  end
end

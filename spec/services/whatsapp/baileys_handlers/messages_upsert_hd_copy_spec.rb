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

  def deliver(raw_message)
    params = { webhookVerifyToken: webhook_verify_token, event: 'messages.upsert', data: { type: 'notify', messages: [raw_message] } }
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

  it 'stores the HD copy as its own message when the standard one is not there' do
    expect { deliver(hd_copy('HD5', 'SD5-missing')) }.to change(inbox.messages, :count).by(1)

    expect(stored_bytes(inbox.messages.find_by!(source_id: 'HD5'))).to eq(['hd HD5'])
  end

  # Two workers picking up a backlog run the two jobs together, and the HD one can win the lock.
  it 'ends with the same single message when the HD copy is filed first' do
    deliver(hd_copy('HD9', 'SD9'))
    expect { deliver(standard_copy('SD9')) }.not_to change(Message, :count)

    message = inbox.messages.find_by!(source_id: 'SD9')
    expect(stored_bytes(message)).to eq(['hd HD9'])
    expect(message.content_attributes['hd_source_id']).to eq('HD9')
    expect(inbox.messages.where(source_id: 'HD9')).to be_empty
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
end

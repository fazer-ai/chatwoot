require 'rails_helper'

# Contract specs backed by real Click-to-WhatsApp ad payload shapes captured from
# the wild, so a provider serialization change is caught instead of trusting the
# hand-built hashes elsewhere:
# - Baileys externalAdReply field names per the WAProto + EvolutionAPI #1252;
#   mediaType is the numeric proto enum (2 = VIDEO) because our baileys-api
#   forwards the raw Baileys object via JSON.stringify (no enum->string mapping).
#   Other wrappers (EvolutionAPI) emit the string "VIDEO"; both are handled.
# - Z-API externalAdReply per its webhook docs (developer.z-api.io, "Anúncio (Ad)"):
#   top level of the payload, not in a contextInfo, with an uppercase mediaType.
# - Cloud referral object per Meta's webhook docs (media_type is a lowercase string).
describe 'WhatsApp Click-to-WhatsApp referral (real payload shapes)' do # rubocop:disable RSpec/DescribeClass
  def load_fixture(name)
    JSON.parse(Rails.root.join('spec/fixtures/files/whatsapp', name).read).with_indifferent_access
  end

  describe 'Baileys externalAdReply (numeric mediaType)' do
    let(:webhook_verify_token) { 'valid_token' }
    let!(:channel) do
      create(:channel_whatsapp, provider: 'baileys', provider_config: { webhook_verify_token: webhook_verify_token },
                                validate_provider_config: false, received_messages: false)
    end

    before do
      stub_request(:get, /profile-picture-url/).to_return(status: 200, body: { data: { profilePictureUrl: nil } }.to_json)
    end

    # Scope the dedupe cleanup to this inbox so it can't wipe keys other specs
    # are using against the same Redis DB.
    after do
      Redis::Alfred.scan_each(match: "MESSAGE_SOURCE_KEY::#{channel.inbox.id}_*") { |key| Redis::Alfred.delete(key) }
    end

    it 'normalizes the real ad payload into referral (message) and entry_point (conversation)' do
      params = load_fixture('baileys_ctwa_ad.json').merge(webhookVerifyToken: webhook_verify_token)

      Whatsapp::IncomingMessageBaileysService.new(inbox: channel.inbox, params: params).perform

      message = channel.inbox.messages.last
      expect(message.content_attributes['referral']).to include(
        'source_type' => 'ad',
        'source_id' => '1120214541917380261',
        'source_url' => 'https://fb.me/criativox',
        'ctwa_clid' => 'AaRDg86i-z5_xrIOfs9Adr1example',
        'title' => 'Agende ja sua Avaliacao',
        'media_type' => 'video',
        'thumbnail_url' => 'https://scontent.xx.fbcdn.net/v/thumb.jpg'
      )
      expect(message.conversation.additional_attributes['entry_point']).to eq('source' => 'ctwa_ad', 'app' => 'facebook')
    end
  end

  describe 'Z-API externalAdReply (top level)' do
    let!(:channel) { create(:channel_whatsapp, provider: 'zapi', validate_provider_config: false, received_messages: false) }
    let(:params) { load_fixture('zapi_ctwa_ad.json') }
    let(:referral) do
      {
        'source_type' => 'ad',
        'source_id' => '23722824350495506',
        'source_url' => 'https://fb.me/example',
        'ctwa_clid' => 'Aff-niaAw7V94N8LGd79example',
        'title' => 'Titulo',
        'body' => 'texto do anuncio',
        'media_type' => 'image',
        'thumbnail_url' => 'https://scontent.xx.fbcdn.net/v/thumb.jpg'
      }
    end

    after do
      Redis::Alfred.scan_each(match: "MESSAGE_SOURCE_KEY::#{channel.inbox.id}_*") { |key| Redis::Alfred.delete(key) }
    end

    def receive(payload)
      Webhooks::WhatsappEventsJob.new.handle_message_events(channel, payload)
      channel.inbox.messages.last
    end

    it 'normalizes the documented ad payload into the message and the conversation it opens' do
      message = receive(params)

      expect(message.content).to eq('mensagem recebida')
      expect(message.content_attributes['referral']).to eq(referral)
      expect(message.conversation.additional_attributes['referral']).to eq(referral)
    end

    it 'keeps the first ad on the conversation when a later message comes from another one' do
      receive(params)
      second = receive(params.merge(messageId: 'ZAPI_CTWA_AD_2', externalAdReply: params[:externalAdReply].merge(title: 'Outro')))

      expect(second.content_attributes.dig('referral', 'title')).to eq('Outro')
      expect(second.conversation.messages.count).to eq(2)
      expect(second.conversation.additional_attributes['referral']).to eq(referral)
    end

    it 'keeps the ad when the message is a media one' do
      stub_request(:get, 'https://z-api.example/photo.jpg').to_return(status: 200, body: 'image', headers: { 'Content-Type' => 'image/jpeg' })
      message = receive(params.except(:text).merge(image: { imageUrl: 'https://z-api.example/photo.jpg', caption: 'foto', mimeType: 'image/jpeg' }))

      expect(message.content).to eq('foto')
      expect(message.content_attributes['referral']).to eq(referral)
    end

    it 'uses the ad title as content when the click carries no text' do
      message = receive(params.merge(text: { message: '' }))

      expect(message.content).to eq('Titulo')
      expect(message.content_attributes['referral']).to eq(referral)
    end

    it 'stores no referral when the payload brings a null ad' do
      message = receive(params.merge(externalAdReply: nil))

      expect(message.content_attributes).not_to have_key('referral')
      expect(message.conversation.additional_attributes).not_to have_key('referral')
    end
  end

  describe 'Cloud referral object' do
    let!(:channel) { create(:channel_whatsapp, provider: 'whatsapp_cloud', sync_templates: false, validate_provider_config: false) }

    after do
      Redis::Alfred.scan_each(match: "MESSAGE_SOURCE_KEY::#{channel.inbox.id}_*") { |key| Redis::Alfred.delete(key) }
    end

    it 'normalizes the real referral object into the message and conversation' do
      params = load_fixture('cloud_ctwa_referral.json')

      Whatsapp::IncomingMessageWhatsappCloudService.new(inbox: channel.inbox, params: params).perform

      message = channel.inbox.messages.last
      expect(message.content_attributes['referral']).to include(
        'source_type' => 'ad',
        'source_id' => '1120214541917380261',
        'ctwa_clid' => 'AaRDg86i-z5_xrIOfs9Adr1example',
        'title' => 'Agende ja sua Avaliacao',
        'media_type' => 'video',
        'thumbnail_url' => 'https://scontent.xx.fbcdn.net/v/thumb.jpg'
      )
      expect(message.conversation.additional_attributes['referral']).to include('ctwa_clid' => 'AaRDg86i-z5_xrIOfs9Adr1example')
    end
  end
end

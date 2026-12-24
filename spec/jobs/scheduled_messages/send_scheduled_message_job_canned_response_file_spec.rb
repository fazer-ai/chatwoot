require 'rails_helper'

# A canned response's file reaches a scheduled message by the signed id of its own blob, so what the
# customer gets is the canned response's file: its name and its type, on every WhatsApp provider.
RSpec.describe ScheduledMessages::SendScheduledMessageJob, type: :job do
  let(:account) { create(:account) }
  let(:canned_response) do
    create(:canned_response, account: account).tap do |response|
      response.files.attach(io: Rails.root.join('spec/assets/sample.pdf').open, filename: 'Catálogo de preços.pdf', content_type: 'application/pdf')
    end
  end
  let(:canned_blob) { canned_response.files.first.blob }
  let(:channel) do
    create(:channel_whatsapp, account: account, provider: provider, sync_templates: false, validate_provider_config: false)
  end
  let(:conversation) do
    contact = create(:contact, account: account, phone_number: '+5541999990000')
    contact_inbox = create(:contact_inbox, contact: contact, inbox: channel.inbox, source_id: '5541999990000')
    create(:conversation, account: account, inbox: channel.inbox, contact: contact, contact_inbox: contact_inbox)
  end
  let(:scheduled_message) do
    create(:scheduled_message, account: account, inbox: channel.inbox, conversation: conversation,
                               content: 'Segue a tabela', attachment: canned_blob.signed_id)
  end
  let(:json) { { 'Content-Type' => 'application/json' } }

  def send_scheduled_message
    create(:message, message_type: :incoming, account: account, inbox: channel.inbox, conversation: conversation)
    scheduled_message
    travel_to(3.minutes.from_now) do
      described_class.new.perform(scheduled_message.id)
      Whatsapp::SendOnWhatsappService.new(message: scheduled_message.reload.message).perform
    end
  end

  context 'when the inbox is on whatsapp_cloud' do
    let(:provider) { 'whatsapp_cloud' }

    it 'uploads it with its type and sends it as a document with its name' do
      upload = stub_request(:post, %r{graph\.facebook\.com/.*/123456789/media})
               .with { |request| request.body.b.include?('Content-Type: application/pdf') && request.body.b.include?('%PDF') }
               .to_return(status: 200, body: { id: 'media_1' }.to_json, headers: json)
      send = stub_request(:post, %r{graph\.facebook\.com/.*/123456789/messages})
             .with(body: hash_including(type: 'document',
                                        document: { id: 'media_1', caption: 'Segue a tabela', filename: 'Catálogo de preços.pdf' }))
             .to_return(status: 200, body: { messages: [{ id: 'wamid.1' }] }.to_json, headers: json)

      send_scheduled_message

      expect(upload).to have_been_requested
      expect(send).to have_been_requested
    end
  end

  context 'when the inbox is on baileys' do
    let(:provider) { 'baileys' }

    it 'sends it as a document with its name and type' do
      content = { fileName: 'Catálogo de preços.pdf', caption: 'Segue a tabela', mimetype: 'application/pdf',
                  document: Base64.strict_encode64(canned_blob.download) }
      send = stub_request(:post, %r{baileys\.api/connections/.*/send-message})
             .with(body: hash_including(messageContent: content))
             .to_return(status: 200, body: { data: { key: { id: 'msg_1' }, messageTimestamp: 1.minute.ago.to_i } }.to_json, headers: json)

      send_scheduled_message

      expect(send).to have_been_requested
    end
  end

  context 'when the inbox is on zapi' do
    let(:provider) { 'zapi' }

    it 'sends it as a pdf document with its name' do
      send = stub_request(:post, %r{api\.z-api\.io/.*/send-document/pdf\z})
             .with(body: hash_including(fileName: 'Catálogo de preços.pdf', caption: 'Segue a tabela',
                                        document: "data:application/pdf;base64,#{Base64.strict_encode64(canned_blob.download)}"))
             .to_return(status: 200, body: { messageId: 'msg_1' }.to_json, headers: json)

      send_scheduled_message

      expect(send).to have_been_requested
    end
  end

  # UAZAPI fetches the file itself, so it gets an address that serves the canned response's blob as a pdf.
  context 'when the inbox is on uazapi' do
    let(:provider) { 'uazapi' }

    before do
      allow(Resolv).to receive(:getaddresses).and_call_original
      allow(Resolv).to receive(:getaddresses).with('uazapi.test').and_return(['93.184.216.34'])
    end

    it 'sends it as a document with its name and the address of its file' do
      body = nil
      stub_request(:post, 'https://uazapi.test/send/media')
        .with { |request| body = JSON.parse(request.body) }
        .to_return(status: 200, body: { messageid: '3EB0AAAA' }.to_json, headers: json)

      send_scheduled_message

      expect(body).to include('type' => 'document', 'docName' => 'Catálogo de preços.pdf', 'text' => 'Segue a tabela')
      travel_to(3.minutes.from_now) { expect(served_by(body['file'])).to include('key' => canned_blob.key, 'content_type' => 'application/pdf') }
    end

    def served_by(url)
      ActiveStorage.verifier.verified(url[%r{/disk/([^/]+)/}, 1], purpose: :blob_key)
    end
  end

  context 'when the inbox is on the native provider' do
    let(:provider) { 'native' }
    let(:client) { instance_double(Whatsapp::Connector::Client) }

    it 'hands the connector a document with its name and type' do
      command = nil
      allow(Whatsapp::Connector::Client).to receive(:new).and_return(client)
      allow(client).to receive(:call) do |sent, **|
        command = sent
        { 'message_id' => sent.message_id, 'timestamp' => 1_755_440_000_123 }
      end

      send_scheduled_message

      expect(command.content).to have_attributes(kind: 'document', filename: 'Catálogo de preços.pdf', mime: 'application/pdf',
                                                 caption: 'Segue a tabela')
      expect(command.content.ref).to have_attributes(mime: 'application/pdf', size: canned_blob.byte_size)
    end
  end

  # The scheduled message and the canned response share the blob, and it belongs to the canned response.
  context 'when the file is not sent after all' do
    let(:provider) { 'whatsapp_cloud' }

    it 'leaves the file to the canned response when the scheduled message is deleted' do
      perform_enqueued_jobs(only: ActiveStorage::PurgeJob) { scheduled_message.destroy! }

      expect(canned_response.reload.files.first.download).to start_with('%PDF')
    end

    it 'leaves the file to the canned response when it is taken off the scheduled message' do
      scheduled_message.attachment.purge

      expect(canned_response.reload.files.first.download).to start_with('%PDF')
    end
  end
end

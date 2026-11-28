require 'rails_helper'

RSpec.describe Attachment, '#withhold!' do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:message) { create(:message, account: account) }
  let(:attachment) { attachment_with(:image, 'avatar.png', 'image/png') }

  def attachment_with(file_type, fixture, content_type)
    attachment = message.attachments.new(account: account, file_type: file_type, meta: { 'image_description' => 'what the file shows' })
    attachment.file.attach(io: Rails.root.join('spec/assets', fixture).open, filename: fixture, content_type: content_type)
    attachment.save!
    attachment
  end

  it 'takes the file out of the attachment and keeps the blob and the stored object' do
    blob = attachment.file.blob

    expect { attachment.withhold!(admin) }.not_to have_enqueued_job(ActiveStorage::PurgeJob)

    expect(attachment.reload.file).not_to be_attached
    expect(ActiveStorage::Blob.exists?(blob.id)).to be(true)
    expect(blob.service.exist?(blob.key)).to be(true)
    expect(attachment.meta['withheld']).to include('by_type' => 'User', 'by_id' => admin.id,
                                                   'blob_id' => blob.id, 'checksum' => blob.checksum)
  end

  it 'leaves the blob, with its own copy of the record, when the message deletes its attachments' do
    blob = attachment.file.blob
    attachment.withhold!(admin)

    expect { message.attachments.destroy_all }.not_to have_enqueued_job(ActiveStorage::PurgeJob)

    expect(blob.service.exist?(blob.key)).to be(true)
    expect(blob.reload.metadata['withheld']).to include('message_id' => message.id, 'conversation_id' => message.conversation_id,
                                                        'attachment_id' => attachment.id, 'checksum' => blob.checksum)
  end

  it 'keeps the first record on a second call' do
    attachment.withhold!(admin)
    first = attachment.reload.meta['withheld']

    expect(attachment.withhold!(create(:user, account: account, role: :administrator))).to be(false)
    expect(attachment.reload.meta['withheld']).to eq(first)
  end

  it 'serializes without the file, the stored description or any url' do
    attachment.withhold!(admin)

    data = attachment.reload.push_event_data

    expect(data).to include(id: attachment.id, file_type: 'image', withheld: true, data_url: '', thumb_url: '', meta: {})
  end

  it 'serializes a withheld audio without dereferencing the missing file' do
    audio = attachment_with(:audio, 'sample.mp3', 'audio/mpeg')
    audio.withhold!(admin)

    expect(audio.reload.push_event_data).to include(withheld: true, data_url: '')
  end

  it 'hides an external url too' do
    linked = message.attachments.create!(account: account, file_type: :image, external_url: 'https://cdn.example.com/a.png')

    linked.withhold!(admin)

    expect(linked.reload.push_event_data[:data_url]).to eq('')
    expect(linked.external_url).to eq('https://cdn.example.com/a.png')
  end

  it 'moves the meta written about the content into the record, out of every reader of meta' do
    audio = attachment_with(:audio, 'sample.mp3', 'audio/mpeg')
    audio.update!(meta: { 'transcribed_text' => 'what was said' })

    audio.withhold!(admin)

    expect(audio.reload.meta['transcribed_text']).to be_nil
    expect(audio.withheld_record['meta']).to eq('transcribed_text' => 'what was said')
    expect(message.reload.content_for_llm).not_to include('what was said')
  end

  it 'keeps the record when the meta is written again afterwards' do
    attachment.withhold!(admin)

    attachment.reload.update!(meta: { 'transcribed_text' => 'late' })

    expect(attachment.reload.withheld_record).to include('blob_id' => attachment.withheld_file.blob.id)
    expect(attachment.meta['transcribed_text']).to be_nil
  end

  it 'ignores a withheld key that a meta write tries to set' do
    attachment.update!(meta: { 'withheld' => { 'at' => 'forged' } })

    expect(attachment.reload).not_to be_withheld
    expect(attachment.withhold!(admin)).to be(true)
    expect(attachment.reload.file).not_to be_attached
  end

  it 'keeps the blob owned, so a purge through another attachment of the same blob stops' do
    blob = attachment.file.blob
    sharing = message.attachments.new(account: account, file_type: :image)
    sharing.file.attach(blob)
    sharing.save!
    attachment.withhold!(admin)

    perform_enqueued_jobs { sharing.destroy! }

    expect(ActiveStorage::Blob.exists?(blob.id)).to be(true)
    expect(blob.service.exist?(blob.key)).to be(true)
    expect(attachment.reload.withheld_file.blob).to eq(blob)
  end

  it 'withholds a file over an upload limit lowered after it was accepted' do
    widget_message = create(:message, account: account, inbox: create(:inbox, account: account, channel: create(:channel_widget, account: account)))
    large = widget_message.attachments.new(account: account, file_type: :file)
    large.file.attach(io: Rails.root.join('spec/assets/large_file.pdf').open, filename: 'large_file.pdf', content_type: 'application/pdf')
    large.save!
    allow(GlobalConfigService).to receive(:load).and_call_original
    allow(GlobalConfigService).to receive(:load).with('MAXIMUM_FILE_UPLOAD_SIZE', 40).and_return(1)

    expect(large.withhold!(admin)).to be(true)
    expect(large.reload.file).not_to be_attached
  end

  it 'is not offered as a file to send any more' do
    attachment.withhold!(admin)

    expect(attachment.reload.with_attached_file?).to be(false)
  end
end

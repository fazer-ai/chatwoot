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

  it 'leaves the blob in place when the attachment row is destroyed afterwards' do
    blob = attachment.file.blob
    attachment.withhold!(admin)

    expect { attachment.reload.destroy! }.not_to have_enqueued_job(ActiveStorage::PurgeJob)

    expect(ActiveStorage::Blob.exists?(blob.id)).to be(true)
    expect(blob.service.exist?(blob.key)).to be(true)
  end

  it 'records a super admin under the user type, the one a reader looks up' do
    super_admin = create(:super_admin)

    attachment.withhold!(super_admin)

    expect(attachment.reload.meta['withheld']).to include('by_type' => 'User', 'by_id' => super_admin.id)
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

    expect(data).to include(id: attachment.id, file_type: 'image', withheld: true, data_url: '', thumb_url: '')
    expect(data[:meta].keys).to eq(['withheld'])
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
end

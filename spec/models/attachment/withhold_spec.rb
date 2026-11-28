require 'rails_helper'

RSpec.describe Attachment, '#withhold!' do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:message) { create(:message, account: account, message_type: :incoming) }
  let(:attachment) { attachment_with(:image, 'avatar.png', 'image/png') }

  def attachment_with(file_type, fixture, content_type, on: message)
    attachment = on.attachments.new(account: account, file_type: file_type, meta: { 'image_description' => 'what the file shows' })
    attachment.file.attach(io: Rails.root.join('spec/assets', fixture).open, filename: fixture, content_type: content_type)
    attachment.save!
    attachment
  end

  it 'moves the file to its withholding record and keeps the blob and the stored object' do
    blob = attachment.file.blob

    expect { attachment.withhold!(admin) }.not_to have_enqueued_job(ActiveStorage::PurgeJob)

    expect(attachment.reload.file).not_to be_attached
    expect(attachment).to be_withheld
    expect(blob.service.exist?(blob.key)).to be(true)
    expect(attachment.withholding).to have_attributes(blob_id: blob.id, checksum: blob.checksum, withheld_by: admin,
                                                      original_file_type: 'image', message_id: message.id,
                                                      conversation_id: message.conversation_id)
    expect(attachment.withholding.file.blob).to eq(blob)
    expect(ActiveStorage::Blob.find(blob.id)).to have_attributes(key: blob.key, checksum: blob.checksum)
  end

  it 'keeps the very same blob row, so the custody record cites its id, key and checksum' do
    blob = attachment.file.blob
    attributes = blob.reload.attributes.slice('id', 'key', 'checksum', 'byte_size', 'service_name')

    attachment.withhold!(admin)

    expect(ActiveStorage::Blob.find(blob.id).attributes.slice(*attributes.keys)).to eq(attributes)
    expect(ActiveStorage::Blob.where(key: blob.key).count).to eq(1)
  end

  it 'deletes the thumbnails made from the file and keeps the original object' do
    blob = attachment.file.blob
    variant = blob.variant(resize_to_limit: [8, 8]).processed
    variant_key = variant.image.blob.key

    perform_enqueued_jobs(only: WithheldDerivedFilesCleanupJob) { attachment.withhold!(admin) }

    expect(ActiveStorage::VariantRecord.where(blob_id: blob.id)).to be_empty
    expect(blob.service.exist?(variant_key)).to be(false)
    expect(blob.service.exist?(blob.key)).to be(true)
  end

  it 'keeps the stored object from a purge that loaded the old blob before the withholding' do
    blob = ActiveStorage::Blob.find(attachment.file.blob.id)
    attachment.withhold!(admin)

    blob.purge

    expect(blob.service.exist?(blob.key)).to be(true)
    expect(attachment.withholding.file.blob.download).to be_present
  end

  it 'retires the thumbnail rows at once and deletes their objects by a job that survives a storage error' do
    blob = attachment.file.blob
    variant_blob = blob.variant(resize_to_limit: [8, 8]).processed.image.blob

    expect { attachment.withhold!(admin) }
      .to have_enqueued_job(WithheldDerivedFilesCleanupJob).with(variant_blob.service_name, [variant_blob.key])
    expect(ActiveStorage::Blob.exists?(variant_blob.id)).to be(false)
    expect(blob.service.exist?(variant_blob.key)).to be(true)

    calls = 0
    allow(variant_blob.service).to receive(:delete).and_wrap_original do |original, key|
      calls += 1
      raise Errno::ECONNRESET if calls == 1

      original.call(key)
    end
    expect { WithheldDerivedFilesCleanupJob.perform_now(variant_blob.service_name, [variant_blob.key]) }
      .to have_enqueued_job(WithheldDerivedFilesCleanupJob)
    WithheldDerivedFilesCleanupJob.perform_now(variant_blob.service_name, [variant_blob.key])
    expect(blob.service.exist?(variant_blob.key)).to be(false)
  end

  it 'retires a representation made from a thumbnail along with the thumbnail' do
    blob = attachment.file.blob
    thumb = blob.variant(resize_to_limit: [8, 8]).processed.image.blob
    nested = thumb.variant(resize_to_limit: [4, 4]).processed.image.blob

    expect(attachment.withhold!(admin)).to be(true)
    expect(ActiveStorage::Blob.where(id: [thumb.id, nested.id])).to be_empty
    expect(ActiveStorage::VariantRecord.where(blob_id: [blob.id, thumb.id])).to be_empty
  end

  it 'refuses, as :shared, when another message holds a thumbnail of the file' do
    thumb = attachment.file.blob.variant(resize_to_limit: [8, 8]).processed.image.blob
    other = create(:message, account: account).attachments.new(account: account, file_type: :image)
    other.file.attach(thumb)
    other.save!

    expect(attachment.withhold!(admin)).to eq(:shared)
    expect(attachment.reload).not_to be_withheld
    expect(other.reload.file.blob).to eq(thumb)
  end

  it 'deletes derived objects only after the commit' do
    blob = attachment.file.blob
    variant_key = blob.variant(resize_to_limit: [8, 8]).processed.image.blob.key

    ActiveRecord::Base.transaction do
      attachment.withhold!(admin)
      expect(blob.service.exist?(variant_key)).to be(true)
      raise ActiveRecord::Rollback
    end

    expect(blob.service.exist?(variant_key)).to be(true)
    expect(ActiveStorage::VariantRecord.where(blob_id: blob.id)).to exist
  end

  it 'share-locks the blob row before checking it, so an attach waits for a withholding in flight' do
    blob = attachment.file.blob
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }
    ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') do
      ActiveStorage::Attachment.new(name: 'avatar', record: admin, blob: blob).valid?
    end

    lock_at = queries.index { |sql| sql.include?('FOR SHARE') && sql.include?('active_storage_blobs') }
    check_at = queries.index { |sql| sql.include?('attachment_withholdings') }
    expect(lock_at).to be < check_at
  end

  it 'refuses the withheld blob to a record of any other model' do
    attachment.withhold!(admin)
    blob = attachment.withholding.file.blob

    expect { ActiveStorage::Attachment.create!(name: 'avatar', record: admin, blob: blob) }
      .to raise_error(ActiveRecord::RecordInvalid, /withheld/)
  end

  it 'marks the row in meta with who withheld it and which file, and keeps that meta out of payloads' do
    blob = attachment.file.blob

    attachment.withhold!(admin)

    expect(attachment.reload.meta).to eq(
      'withheld_at' => attachment.withheld_at.utc.iso8601(3), 'withheld_by' => { 'type' => 'User', 'id' => admin.id },
      'original_blob_id' => blob.id, 'original_blob_checksum' => blob.checksum
    )
    expect(attachment.push_event_data[:meta]).to eq({})
  end

  it 'records a super admin under the user type, the one a reader looks up' do
    super_admin = create(:super_admin)

    attachment.withhold!(super_admin)

    expect(attachment.reload.withholding.withheld_by_type).to eq('User')
  end

  it 'keeps the first record on a second call' do
    attachment.withhold!(admin)

    expect(attachment.reload.withhold!(create(:user, account: account, role: :administrator))).to be(false)
    expect(AttachmentWithholding.where(attachment_id: attachment.id).pluck(:withheld_by_id)).to eq([admin.id])
  end

  it 'serializes without the file, the stored description or any url' do
    attachment.withhold!(admin)

    expect(attachment.reload.push_event_data).to include(id: attachment.id, withheld: true, data_url: '', thumb_url: '', meta: {})
  end

  it 'serializes a withheld audio without dereferencing the missing file' do
    audio = attachment_with(:audio, 'sample.mp3', 'audio/mpeg')
    audio.withhold!(admin)

    expect(audio.reload.push_event_data).to include(withheld: true, data_url: '')
  end

  it 'moves an external url and the content meta into the record, out of every reader of the attachment' do
    audio = attachment_with(:audio, 'sample.mp3', 'audio/mpeg')
    audio.update!(meta: { 'transcribed_text' => 'what was said' }, external_url: 'https://cdn.example.com/a.ogg')

    audio.withhold!(admin)

    expect(audio.reload).to have_attributes(external_url: nil, file_type: 'fallback')
    expect(audio.meta.keys).to contain_exactly('withheld_at', 'withheld_by', 'original_blob_id', 'original_blob_checksum')
    expect(audio.withholding).to have_attributes(original_meta: { 'transcribed_text' => 'what was said' },
                                                 original_external_url: 'https://cdn.example.com/a.ogg',
                                                 original_file_type: 'audio')
    expect(message.reload.content_for_llm).not_to include('what was said')
    expect(message.attachments.where(file_type: :audio)).to be_empty
  end

  it 'keeps the content out when a write prepared before the withholding saves afterwards' do
    stale = described_class.find(attachment.id)
    attachment.withhold!(admin)

    stale.update!(meta: { 'transcribed_text' => 'late' }, external_url: 'https://cdn.example.com/late.png')

    expect(attachment.reload).to have_attributes(external_url: nil, file_type: 'fallback')
    expect(attachment.meta).not_to have_key('transcribed_text')
    expect(attachment.meta).to have_key('withheld_at')
    expect(attachment).to be_withheld
  end

  it 'keeps the record and the file when the message deletes its attachments' do
    blob = attachment.file.blob
    attachment.withhold!(admin)

    expect { message.attachments.destroy_all }.not_to have_enqueued_job(ActiveStorage::PurgeJob)

    withholding = AttachmentWithholding.find_by!(attachment_id: attachment.id)
    expect(withholding.file.blob).to have_attributes(key: blob.key, checksum: blob.checksum)
    expect(blob.service.exist?(blob.key)).to be(true)
  end

  it 'refuses, as :shared, a blob another attachment of the same account holds (an email forward)' do
    sharing = create(:message, account: account).attachments.new(account: account, file_type: :image)
    sharing.file.attach(attachment.file.blob)
    sharing.save!

    expect(attachment.withhold!(admin)).to eq(:shared)
    expect(attachment.reload).not_to be_withheld
  end

  it 'refuses a new attachment that hands over a withheld blob' do
    attachment.withhold!(admin)
    blob = attachment.withholding.file.blob
    reuse = create(:message, account: account).attachments.new(account: account, file_type: :image)
    reuse.file.attach(blob)

    expect(reuse).not_to be_valid
    expect(reuse.errors[:file]).to include('was withheld')
  end

  it 'withholds a file over an upload limit lowered after it was accepted' do
    widget_inbox = create(:inbox, account: account, channel: create(:channel_widget, account: account))
    large = attachment_with(:file, 'large_file.pdf', 'application/pdf', on: create(:message, account: account, inbox: widget_inbox))
    allow(GlobalConfigService).to receive(:load).and_call_original
    allow(GlobalConfigService).to receive(:load).with('MAXIMUM_FILE_UPLOAD_SIZE', 40).and_return(1)

    expect(large.withhold!(admin)).to be(true)
    expect(large.reload.file).not_to be_attached
  end

  it 'is not offered as a file to send any more' do
    attachment.withhold!(admin)

    expect(attachment.reload.with_attached_file?).to be(false)
  end

  it 'goes with the account, file included' do
    attachment.withhold!(admin)
    blob = attachment.withholding.file.blob

    account.destroy!
    withholding_jobs = ->(job) { job['arguments'].to_s.include?('AttachmentWithholding') || job['job_class'] == 'ActiveStorage::PurgeJob' }
    perform_enqueued_jobs(only: withholding_jobs)
    perform_enqueued_jobs(only: withholding_jobs)

    expect(AttachmentWithholding.where(attachment_id: attachment.id)).to be_empty
    expect(ActiveStorage::Blob.exists?(blob.id)).to be(false)
  end

  it 'purges the file as soon as the record goes, with no window for the old addresses' do
    attachment.withhold!(admin)
    blob = attachment.withholding.file.blob

    attachment.withholding.destroy!

    expect(ActiveStorage::Blob.exists?(blob.id)).to be(false)
    expect(blob.service.exist?(blob.key)).to be(false)
  end

  it 'answers nil, under the lock, for what holds no file' do
    location = message.attachments.create!(account: account, file_type: :location, coordinates_lat: 1, coordinates_long: 2)

    expect(location.withhold!(admin)).to be_nil
    expect(location.reload).not_to be_withheld
  end

  it 'takes the blob row out inside the destroy transaction, before anything waits for the commit' do
    attachment.withhold!(admin)
    withholding = attachment.withholding
    blob = withholding.file.blob
    signed_id = blob.signed_id

    ActiveRecord::Base.transaction do
      withholding.destroy!

      expect { ActiveStorage::Blob.find_signed!(signed_id) }.to raise_error(ActiveRecord::RecordNotFound)
      expect(AttachmentWithholding.blob_servable?(blob.id)).to be(false)
      raise ActiveRecord::Rollback
    end
  end

  it 'purges a blob after the commit once the other withholding holding it is gone' do
    attachment.withhold!(admin)
    withholding = attachment.withholding
    blob = withholding.file.blob
    other = AttachmentWithholding.create!(account: account, conversation_id: 0, message_id: 0, attachment_id: 0,
                                          withheld_by: admin, original_file_type: :image)
    ActiveStorage::Attachment.create!(name: 'file', record: other, blob: blob)
    allow(withholding).to receive(:delete_stored_file).and_wrap_original do |original|
      ActiveStorage::Attachment.where(blob_id: blob.id).delete_all
      original.call
    end

    withholding.destroy!

    expect(ActiveStorage::Blob.exists?(blob.id)).to be(false)
  end

  it 'refuses, as :shared, a blob that another account also holds' do
    blob = attachment.file.blob
    other = create(:message).attachments.new(account: create(:account), file_type: :image)
    other.account = other.message.account
    other.file.attach(blob)
    other.save!

    expect(attachment.withhold!(admin)).to eq(:shared)
    expect(attachment.reload).not_to be_withheld
    expect(AttachmentWithholding.blob_servable?(blob.id)).to be(true)
  end

  context 'when a withholding already holds the blob' do
    def held_by(withholding_account)
      blob = attachment.file.blob
      record = AttachmentWithholding.create!(account: withholding_account, conversation_id: 0, message_id: 0, attachment_id: 0, blob_id: blob.id,
                                             withheld_by: admin, original_file_type: :image)
      ActiveStorage::Attachment.create!(name: 'file', record: record, blob: blob)
      blob
    end

    it 'withholds when that withholding is of the same account, both holding the same blob' do
      blob = held_by(account)

      expect(attachment.withhold!(admin)).to be(true)
      expect(AttachmentWithholding.where(account: account).map { |w| w.file.blob.id }).to all(eq(blob.id))
    end

    it 'refuses, as :shared, when it is of another account' do
      held_by(create(:account))

      expect(attachment.withhold!(admin)).to eq(:shared)
    end
  end
end

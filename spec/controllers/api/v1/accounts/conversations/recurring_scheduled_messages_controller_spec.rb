require 'rails_helper'

RSpec.describe 'Recurring Scheduled Messages API', type: :request do
  let(:account) { create(:account) }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:conversation) { create(:conversation, account: account) }
  let(:price_list) { upload('prices.pdf') }
  let(:content) { 'Our prices' }
  let(:series) { account.recurring_scheduled_messages.last }
  let(:base_params) do
    {
      content: content, status: 'active', scheduled_at: 1.day.from_now.iso8601,
      recurrence_rule: { frequency: 'daily', interval: 1, end_type: 'never' }
    }
  end
  let(:series_url) { "/api/v1/accounts/#{account.id}/conversations/#{conversation.display_id}/recurring_scheduled_messages" }

  def pending
    series.scheduled_messages.pending
  end

  def upload(filename)
    ActiveStorage::Blob.create_and_upload!(io: StringIO.new("content of #{filename}"), filename: filename, content_type: 'application/pdf')
  end

  def update_series(params)
    perform_enqueued_jobs(only: ActiveStorage::PurgeJob) do
      patch "#{series_url}/#{series.id}", params: base_params.merge(params), headers: admin.create_new_auth_token, as: :json
    end
  end

  def send_next_occurrence
    occurrence = pending.first
    occurrence.update_columns(scheduled_at: 1.minute.ago) # rubocop:disable Rails/SkipsModelValidations
    ScheduledMessages::SendScheduledMessageJob.perform_now(occurrence.id)
    occurrence.reload.message
  end

  def filenames(messages)
    messages.map { |message| message.attachments.map { |attachment| attachment.file.filename.to_s } }
  end

  before do
    post series_url, params: base_params.merge(attachment: price_list.signed_id), headers: admin.create_new_auth_token, as: :json
  end

  describe 'PATCH with remove_attachment' do
    it 'takes the file out of the series and of every occurrence still to be sent' do
      update_series(remove_attachment: true)

      expect(response).to have_http_status(:success)
      expect(response.parsed_body).not_to have_key('attachment')
      expect(series.reload.attachment).not_to be_attached
      expect(pending.count).to eq(1)
      sent = Array.new(2) { send_next_occurrence }
      expect(sent.map(&:content)).to eq([content, content])
      expect(filenames(sent)).to eq([[], []])
    end

    it 'keeps the file of the occurrences already sent' do
      sent = send_next_occurrence
      update_series(remove_attachment: true)

      expect(response).to have_http_status(:success)
      expect(sent.reload.attachments.first.file.download).to eq('content of prices.pdf')
    end

    it 'refuses to leave the series empty and changes nothing' do
      occurrence_id = pending.first.id
      update_series(remove_attachment: true, content: '')

      expect(response).to have_http_status(:unprocessable_entity)
      expect(series.reload.content).to eq(content)
      expect(pending.ids).to eq([occurrence_id])
      expect(filenames([send_next_occurrence])).to eq([['prices.pdf']])
      expect(price_list.reload.download).to eq('content of prices.pdf')
    end

    it 'takes a text in place of the file of a series that had only the file' do
      # The API refuses to save a series without a text, so the row is written directly.
      [series, pending.first].each { |record| record.update_columns(content: nil) } # rubocop:disable Rails/SkipsModelValidations
      update_series(content: 'Now a text', remove_attachment: true)

      expect(response).to have_http_status(:success)
      sent = send_next_occurrence
      expect(sent.content).to eq('Now a text')
      expect(filenames([sent])).to eq([[]])
    end
  end

  describe 'PATCH without remove_attachment' do
    it 'sends only the new file when it is replaced, and the sent message keeps the old one' do
      before = send_next_occurrence
      update_series(attachment: upload('new.pdf').signed_id)

      expect(filenames([send_next_occurrence, before.reload])).to eq([['new.pdf'], ['prices.pdf']])
      expect(before.attachments.first.file.download).to eq('content of prices.pdf')
    end

    it 'says whether the series waits for no reply from the customer, on the update and on the list' do
      answers = [true, false].map do |hold|
        update_series(hold_on_reply: hold)
        updated = response.parsed_body['hold_on_reply']
        get series_url, headers: admin.create_new_auth_token, as: :json
        [updated, response.parsed_body['payload'].first['hold_on_reply']]
      end

      expect(answers).to eq([[true, true], [false, false]])
    end

    it 'keeps the file when only the text changes' do
      update_series(content: 'New text')

      sent = send_next_occurrence
      expect(sent.content).to eq('New text')
      expect(filenames([sent])).to eq([['prices.pdf']])
    end
  end
end

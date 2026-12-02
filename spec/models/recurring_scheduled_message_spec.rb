require 'rails_helper'

RSpec.describe RecurringScheduledMessage, type: :model do
  describe 'attachment passed as a signed blob id' do
    let(:recurring) { build(:recurring_scheduled_message) }

    it 'accepts a fresh upload' do
      recurring.attachment = get_blob_for('spec/assets/avatar.png', 'image/png').signed_id

      expect(recurring).to be_valid
    end

    it 'refuses a blob attached in another account' do
      recurring.attachment = create(:message, :with_attachment).attachments.first.file.blob.signed_id

      expect(recurring).not_to be_valid
      expect(recurring.errors[:attachment]).to be_present
    end
  end
end

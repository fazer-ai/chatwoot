require 'rails_helper'

RSpec.describe GroupMessageContent do
  describe '.for!' do
    let(:account) { create(:account) }
    let(:group_contact) { create(:contact, account: account, group_type: :group) }

    it "reads the winner's record when another delivery inserted it first, inside the message's transaction" do
      winner = described_class.create!(account_id: account.id, group_contact_id: group_contact.id, source_id: '3EB0RACE', content: 'oi')
      missed = false
      # The first lookup misses, as it did for a delivery that read before the winner committed.
      allow(described_class).to receive(:find_by).and_wrap_original do |original, *args|
        next original.call(*args) if missed

        missed = true
        nil
      end

      found = Message.transaction do
        record = described_class.for!(group_contact: group_contact, source_id: '3EB0RACE', attributes: { content: 'oi' })
        Message.connection.select_value('SELECT 1')
        record
      end

      expect(found).to eq(winner)
    end
  end
end

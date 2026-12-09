require 'rails_helper'

RSpec.describe Whatsapp::Session::HistoryWindow do
  let(:channel) { instance_double(Channel::Whatsapp, provider_config: config) }
  let(:config) { {} }

  # The settings page shows the same number for an inbox that never saved it
  # (WhatsappHistorySync.vue), so the two have to move together.
  it 'defaults to a week' do
    expect(described_class::DEFAULT_DAYS).to eq(7)
  end

  describe '.cutoff' do
    it 'holds an inbox that never saved the option to the default' do
      freeze_time do
        expect(described_class.cutoff(channel)).to eq(described_class::DEFAULT_DAYS.days.ago)
      end
    end

    context 'with a window saved on the inbox' do
      let(:config) { { 'history_sync_days' => 3 } }

      it 'reads it' do
        freeze_time { expect(described_class.cutoff(channel)).to eq(3.days.ago) }
      end
    end
  end

  describe '.keep?' do
    let(:cutoff) { 3.days.ago }

    it 'keeps what is inside the window and drops what is older' do
      expect(described_class.keep?(1.day.ago, watermark: nil, cutoff: cutoff)).to be(true)
      expect(described_class.keep?(5.days.ago, watermark: nil, cutoff: cutoff)).to be(false)
    end

    # What arrived while the inbox was not receiving is work, whatever its age.
    it 'keeps the gap even when it is older than the window' do
      expect(described_class.keep?(5.days.ago, watermark: 10.days.ago, cutoff: cutoff)).to be(true)
    end

    # No window: only the gap, which is what the importer keeps of a pile nobody asked for.
    it 'keeps only the gap without a window' do
      expect(described_class.keep?(5.days.ago, watermark: 10.days.ago, cutoff: nil)).to be(true)
      expect(described_class.keep?(1.day.ago, watermark: nil, cutoff: nil)).to be(false)
    end

    it 'keeps a message it cannot place in time' do
      expect(described_class.keep?(nil, watermark: nil, cutoff: cutoff)).to be(true)
    end
  end
end

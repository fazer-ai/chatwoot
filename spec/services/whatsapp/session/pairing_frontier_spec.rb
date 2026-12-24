require 'rails_helper'

RSpec.describe Whatsapp::Session::PairingFrontier do
  let(:channel) { create(:channel_whatsapp, provider: 'native', validate_provider_config: false, sync_templates: false) }
  let(:inbox) { channel.inbox }
  let(:conversation) { create(:conversation, inbox: inbox, account: inbox.account) }

  def live!(at) = create(:message, conversation: conversation, inbox: inbox, account: inbox.account, source_id: "L#{at.to_i}", created_at: at)
  def write(at: Time.current, **state) = travel_to(at) { channel.update_provider_connection!(state) }

  it 'knows no pairing on an inbox that only connects and drops' do
    write(connection: 'open')
    write(connection: 'reconnecting')
    write(connection: 'open')

    expect(described_class.known?(inbox)).to be(false)
  end

  [{ qr_data_url: 'data:QR' }, { pairing_code: 'ABCD' }].each do |issued|
    it "reads the coverage as of a pairing by #{issued.keys.first}" do
      before = live!(3.days.ago)
      write(at: 2.hours.ago, connection: 'connecting', **issued)
      live!(1.hour.ago)

      expect(described_class.read(inbox)).to be_within(1.second).of(before.created_at)
    end
  end

  it 'takes a QR that replaces another as the same pairing' do
    write(at: 3.hours.ago, connection: 'connecting', qr_data_url: 'data:QR1')
    live!(2.hours.ago)
    write(at: 1.hour.ago, connection: 'connecting', qr_data_url: 'data:QR2')

    expect(described_class.read(inbox)).to be_nil
  end

  # The events of one session are filed by different workers, so a QR can be written last.
  it 'ignores a QR that lands on an open session' do
    before = live!(3.days.ago)
    write(at: 2.hours.ago, connection: 'connecting', qr_data_url: 'data:QR1')
    write(at: 2.hours.ago, connection: 'open')
    described_class.dump_delivered(inbox)
    live!(1.hour.ago)
    write(connection: 'connecting', qr_data_url: 'data:QR1')

    expect(described_class.read(inbox)).to be_within(1.second).of(before.created_at)
  end

  it 'asks the messages once for a dump and again after the next pairing' do
    live!(3.days.ago)
    write(at: 2.hours.ago, connection: 'connecting', qr_data_url: 'data:QR1')
    allow(Whatsapp::Session::Inbound::Coverage).to receive(:watermark).and_call_original
    2.times { described_class.read(inbox) }
    expect(Whatsapp::Session::Inbound::Coverage).to have_received(:watermark).once

    described_class.dump_delivered(inbox)
    write(connection: 'open')
    latest = live!(1.hour.ago)
    write(connection: 'close')
    write(connection: 'connecting', qr_data_url: 'data:QR2')

    expect(described_class.read(inbox)).to be_within(1.second).of(latest.created_at)
  end

  # The oldest attempt is the one with the outage behind it.
  it 'keeps the first pairing through more attempts than it has room for' do
    before = live!(3.days.ago)
    (described_class::MAX_STARTS + 3).times do |attempt|
      at = (40 - attempt).minutes.ago
      write(at: at, connection: 'connecting', qr_data_url: "data:#{attempt}")
      write(at: at, connection: 'close')
      live!(at + 10.seconds)
    end

    expect(described_class.read(inbox)).to be_within(1.second).of(before.created_at)
    expect(described_class.starts(inbox).size).to eq(described_class::MAX_STARTS)
  end

  it 'forgets a pairing older than a phone could still be answering' do
    write(at: 31.days.ago, connection: 'connecting', qr_data_url: 'data:QR')

    expect(described_class.known?(inbox)).to be(false)
  end
end

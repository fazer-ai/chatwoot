require 'rails_helper'

RSpec.describe Whatsapp::Session::PairingFrontier do
  let(:channel) { create(:channel_whatsapp, provider: 'native', validate_provider_config: false, sync_templates: false) }
  let(:inbox) { channel.inbox }
  let(:conversation) { create(:conversation, inbox: inbox, account: inbox.account) }

  def live!(at) = create(:message, conversation: conversation, inbox: inbox, account: inbox.account, source_id: "L#{at.to_i}", created_at: at)
  def write(at: Time.current, **state) = travel_to(at) { channel.update_provider_connection!(state) }

  it 'knows nothing of an inbox that only came back' do
    write(connection: 'reconnecting')
    write(connection: 'open')

    expect(described_class.known?(inbox)).to be(false)
  end

  it 'keeps nothing for a provider that brings no history' do
    zapi = create(:channel_whatsapp, provider: 'zapi', validate_provider_config: false, sync_templates: false)

    zapi.update_provider_connection!(connection: 'open')
    zapi.update_provider_connection!(connection: 'close')

    expect(described_class.known?(zapi.inbox)).to be(false)
  end

  it 'asks the messages once a day for a session that flaps, and keeps the first answer' do
    before = live!(3.days.ago)
    allow(Whatsapp::Session::Inbound::Coverage).to receive(:watermark).and_call_original
    noon = 1.day.ago.noon
    3.times do |drop|
      write(at: noon + drop.minutes, connection: 'open')
      write(at: noon + drop.minutes, connection: 'reconnecting')
      live!(noon + drop.minutes + 5.seconds)
    end

    expect(Whatsapp::Session::Inbound::Coverage).to have_received(:watermark).once
    expect(described_class.read(inbox)).to be_within(1.second).of(before.created_at)
  end

  it 'starts from the drop itself on an inbox that never received anything' do
    dropped_at = 5.days.ago
    write(at: 6.days.ago, connection: 'open')
    write(at: dropped_at, connection: 'close')

    expect(described_class.read(inbox)).to be_within(1.second).of(dropped_at)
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
    write(at: 2.hours.ago, connection: 'open')
    live!(1.hour.ago)
    write(connection: 'connecting', qr_data_url: 'data:QR')

    expect(described_class.known?(inbox)).to be(false)
  end

  it 'keeps the coverage before the first of two pairings' do
    before = live!(3.days.ago)
    write(at: 2.hours.ago, connection: 'connecting', qr_data_url: 'data:QR1')
    write(at: 2.hours.ago, connection: 'open')
    live!(1.hour.ago)
    write(connection: 'close')
    write(connection: 'connecting', qr_data_url: 'data:QR2')

    expect(described_class.read(inbox)).to be_within(1.second).of(before.created_at)
  end

  it 'reads from the first pairing on when no live message came between it and the next ones' do
    first = 12.days.ago
    [first, 5.days.ago, 1.hour.ago].each do |at|
      write(at: at, connection: 'connecting', qr_data_url: 'data:QR')
      write(at: at, connection: 'open')
      write(at: at, connection: 'close')
    end
    live!(5.minutes.ago)

    expect(described_class.read(inbox)).to be_within(1.second).of(first)
  end

  it 'does not count from codes nobody scanned before the inbox was ever connected' do
    [20.days.ago, 5.days.ago].each do |at|
      write(at: at, connection: 'connecting', qr_data_url: 'data:QR')
      write(at: at, connection: 'close')
    end
    write(connection: 'connecting', qr_data_url: 'data:QR')
    write(connection: 'open')

    expect(described_class.known?(inbox)).to be(true)
    expect(described_class.read(inbox)).to be_nil
  end

  it 'reads the coverage of a later pairing when the inbox had nothing before the first' do
    write(at: 2.days.ago, connection: 'connecting', qr_data_url: 'data:QR1')
    write(at: 2.days.ago, connection: 'open')
    before = live!(1.day.ago)
    write(connection: 'close')
    write(connection: 'connecting', qr_data_url: 'data:QR2')

    expect(described_class.read(inbox)).to be_within(1.second).of(before.created_at)
  end

  it 'keeps the outage behind any number of codes nobody scanned and of pairings that dropped' do
    offer = lambda do |at|
      write(at: at, connection: 'connecting', qr_data_url: 'data:QR')
      write(at: at, connection: 'close')
    end
    before = live!(4.days.ago)
    12.times { |attempt| offer.call(2.hours.ago + attempt.minutes) }
    expect(described_class.entries(inbox).size).to eq(1)

    12.times do |attempt|
      live!(1.hour.ago + attempt.minutes)
      offer.call(1.hour.ago + attempt.minutes + 10.seconds)
    end

    expect(described_class.read(inbox)).to be_within(1.second).of(before.created_at)
  end

  it 'forgets what is older than a phone could still be answering, and keeps the rest' do
    [40.days.ago, 20.days.ago].each do |at|
      live!(at - 1.hour)
      write(at: at, connection: 'connecting', qr_data_url: 'data:QR')
      write(at: at, connection: 'close')
    end

    expect(described_class.read(inbox)).to be_within(1.minute).of(20.days.ago - 1.hour)
  end
end

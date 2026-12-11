require 'rails_helper'

# The reply box sends an audio bare and the text typed with it right after, as parts of one
# reply tagged `split_reply`. The text has to reach the contact after the audio.
RSpec.describe Whatsapp::SplitReplyOrder do
  let(:channel) { create(:channel_whatsapp, sync_templates: false, validate_provider_config: false) }
  let(:conversation) { create(:conversation, inbox: channel.inbox, account: channel.account) }

  def split_tag(part, parts: 2, id: 'reply-1')
    { 'split_reply' => { 'id' => id, 'part' => part, 'parts' => parts } }
  end

  def audio_part(conversation, content_attributes: split_tag(0), **attrs)
    message = build(:message, message_type: :outgoing, conversation: conversation, account: conversation.account,
                              inbox: conversation.inbox, content: nil, source_id: nil,
                              content_attributes: content_attributes, **attrs)
    attachment = message.attachments.new(account_id: conversation.account_id, file_type: :audio)
    attachment.file.attach(io: Rails.root.join('spec/assets/sample.mp3').open, filename: 'sample.mp3', content_type: 'audio/mpeg')
    message.save!
    message
  end

  def text_part(conversation, content_attributes: split_tag(1), **attrs)
    create(:message, message_type: :outgoing, conversation: conversation, account: conversation.account,
                     inbox: conversation.inbox, content: 'Segue o áudio', content_attributes: content_attributes, **attrs)
  end

  it 'holds the text while the audio of its reply is unsent' do
    audio_part(conversation)
    expect(described_class.wait?(text_part(conversation))).to be(true)
  end

  # The parts are posted at once, so the text can be created before the audio.
  it 'holds the text while the audio of its reply was not even created' do
    expect(described_class.wait?(text_part(conversation))).to be(true)
  end

  it 'holds the text until every earlier part went out' do
    audio_part(conversation, content_attributes: split_tag(0, parts: 3)).update!(source_id: 'wamid.a')
    audio_part(conversation, content_attributes: split_tag(1, parts: 3))
    expect(described_class.wait?(text_part(conversation, content_attributes: split_tag(2, parts: 3)))).to be(true)
  end

  it 'lets the text go once the audio was sent' do
    audio_part(conversation).update!(source_id: 'wamid.audio')
    expect(described_class.wait?(text_part(conversation))).to be(false)
  end

  it 'lets the text go when the audio failed, which will not be sent' do
    audio_part(conversation).update!(status: :failed)
    expect(described_class.wait?(text_part(conversation))).to be(false)
  end

  it 'does not hold a text behind an attachment of another reply' do
    audio_part(conversation).update!(source_id: 'wamid.audio')
    audio_part(conversation, content_attributes: split_tag(0, id: 'reply-2'))
    audio_part(conversation, content_attributes: {})
    expect(described_class.wait?(text_part(conversation))).to be(false)
    expect(described_class.wait?(text_part(conversation, content_attributes: {}))).to be(false)
  end

  it 'does not hold a part behind a later part of its own reply' do
    audio_part(conversation, content_attributes: split_tag(0, parts: 3)).update!(source_id: 'wamid.a')
    audio_part(conversation, content_attributes: split_tag(2, parts: 3))
    expect(described_class.wait?(text_part(conversation, content_attributes: split_tag(1, parts: 3)))).to be(false)
  end

  it 'lets the text go when the audio was deleted' do
    audio_part(conversation).update!(content_attributes: split_tag(0).merge('deleted' => true))
    expect(described_class.wait?(text_part(conversation))).to be(false)
  end

  # The tag comes from the client: a malformed one reads as no tag, never as an error that
  # would stop the send.
  it 'reads a malformed tag as no tag' do
    [
      { 'split_reply' => { 'id' => 'reply-1', 'part' => true, 'parts' => 2 } },
      { 'split_reply' => { 'id' => 'reply-1', 'part' => [1], 'parts' => 2 } },
      { 'split_reply' => { 'id' => 'reply-1', 'part' => '1', 'parts' => 2 } },
      { 'split_reply' => { 'id' => 'reply-1', 'part' => 2, 'parts' => 2 } },
      { 'split_reply' => { 'id' => 1, 'part' => 1, 'parts' => 2 } },
      { 'split_reply' => 'reply-1' }
    ].each do |content_attributes|
      expect(described_class.wait?(text_part(conversation, content_attributes: content_attributes))).to be(false)
    end
  end

  it 'is not thrown off by a malformed tag on another part' do
    audio_part(conversation)
    audio_part(conversation, content_attributes: { 'split_reply' => { 'id' => 'reply-1', 'part' => { 'x' => 1 }, 'parts' => 2 } })
    expect(described_class.wait?(text_part(conversation))).to be(true)
  end

  it 'stops holding the text after the ceiling' do
    expect(described_class.wait?(text_part(conversation, created_at: 3.minutes.ago))).to be(false)
  end

  it 'does not hold the first part, an attachment or a private note' do
    expect(described_class.wait?(text_part(conversation, content_attributes: split_tag(0)))).to be(false)
    expect(described_class.wait?(audio_part(conversation, content_attributes: split_tag(1)))).to be(false)
    expect(described_class.wait?(text_part(conversation, private: true))).to be(false)
  end

  # Twilio's WhatsApp goes through Meta's official API, like Cloud.
  it 'holds the text on a Twilio WhatsApp inbox' do
    twilio = create(:conversation, inbox: create(:channel_twilio_sms, medium: :whatsapp).inbox)
    audio_part(twilio)
    expect(described_class.wait?(text_part(twilio))).to be(true)
  end

  it 'leaves Twilio SMS alone' do
    twilio = create(:conversation, inbox: create(:channel_twilio_sms, medium: :sms).inbox)
    audio_part(twilio)
    expect(described_class.wait?(text_part(twilio))).to be(false)
  end

  it 'leaves other channels alone' do
    telegram = create(:conversation, inbox: create(:channel_telegram).inbox)
    expect(described_class.wait?(text_part(telegram))).to be(false)
  end

  describe 'in SendReplyJob' do
    it 'puts the text back on the queue instead of sending it' do
      audio_part(conversation)
      text = text_part(conversation)
      expect(Whatsapp::SendOnWhatsappService).not_to receive(:new)

      expect { SendReplyJob.perform_now(text.id) }
        .to have_enqueued_job(SendReplyJob).with(text.id).at(a_value_within(1.second).of(2.seconds.from_now))
    end

    # A send-as job left in a queue by an older release (#1138) now runs as a plain reply: it
    # names no other number, and requeues as one.
    it 'requeues a legacy send-as job as a plain reply' do
      audio_part(conversation)
      text = text_part(conversation)

      expect { Whatsapp::Groups::SendAsReplyJob.perform_now(text.id) }
        .to have_enqueued_job(SendReplyJob).with(text.id)
    end
  end
end

require 'rails_helper'

# The reply box sends an audio bare and the text typed with it right after, as two messages.
# The text has to reach the contact after the audio, and only on WhatsApp is it split.
RSpec.describe Whatsapp::SplitReplyOrder do
  let(:channel) { create(:channel_whatsapp, sync_templates: false, validate_provider_config: false) }
  let(:conversation) { create(:conversation, inbox: channel.inbox, account: channel.account) }

  def audio_reply(conversation, **attrs)
    message = build(:message, message_type: :outgoing, conversation: conversation, account: conversation.account,
                              inbox: conversation.inbox, content: nil, source_id: nil, **attrs)
    attachment = message.attachments.new(account_id: conversation.account_id, file_type: :audio)
    attachment.file.attach(io: Rails.root.join('spec/assets/sample.mp3').open, filename: 'sample.mp3', content_type: 'audio/mpeg')
    message.save!
    message
  end

  def text_reply(conversation, **attrs)
    create(:message, message_type: :outgoing, conversation: conversation, account: conversation.account,
                     inbox: conversation.inbox, content: 'Segue o áudio', **attrs)
  end

  it 'holds the text while the audio before it is still unsent' do
    audio_reply(conversation)
    expect(described_class.wait?(text_reply(conversation))).to be(true)
  end

  it 'lets the text go once the audio was sent' do
    audio_reply(conversation).update!(source_id: 'wamid.audio')
    expect(described_class.wait?(text_reply(conversation))).to be(false)
  end

  it 'lets the text go when the audio failed, which will not be sent' do
    audio_reply(conversation).update!(status: :failed)
    expect(described_class.wait?(text_reply(conversation))).to be(false)
  end

  it 'does not hold a text written well after an older unsent attachment' do
    audio_reply(conversation, created_at: 1.minute.ago)
    expect(described_class.wait?(text_reply(conversation))).to be(false)
  end

  it 'stops holding the text after the ceiling' do
    audio_reply(conversation, created_at: 3.minutes.ago)
    expect(described_class.wait?(text_reply(conversation, created_at: 3.minutes.ago + 1.second))).to be(false)
  end

  it 'does not hold the audio itself nor a private note' do
    audio_reply(conversation)
    expect(described_class.wait?(audio_reply(conversation))).to be(false)
    expect(described_class.wait?(text_reply(conversation, private: true))).to be(false)
  end

  it 'does not hold a text sent before the audio' do
    text = text_reply(conversation)
    audio_reply(conversation)
    expect(described_class.wait?(text)).to be(false)
  end

  it 'leaves other channels alone' do
    telegram = create(:conversation, inbox: create(:channel_telegram).inbox)
    audio_reply(telegram)
    expect(described_class.wait?(text_reply(telegram))).to be(false)
  end

  describe 'in SendReplyJob' do
    it 'puts the text back on the queue instead of sending it, on the same job class' do
      audio_reply(conversation)
      text = text_reply(conversation)
      expect(Whatsapp::SendOnWhatsappService).not_to receive(:new)

      expect { SendReplyJob.perform_now(text.id) }
        .to have_enqueued_job(SendReplyJob).with(text.id).at(a_value_within(1.second).of(2.seconds.from_now))
    end

    # A send-as job must stay on its own class, which a worker that ignores the sender
    # cannot take.
    it 'keeps a send-as job on its own class' do
      audio_reply(conversation)
      text = text_reply(conversation)

      expect { Whatsapp::Groups::SendAsReplyJob.perform_now(text.id) }
        .to have_enqueued_job(Whatsapp::Groups::SendAsReplyJob).with(text.id)
    end
  end
end

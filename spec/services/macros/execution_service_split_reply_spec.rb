require 'rails_helper'

# A macro posts all its messages in one job, and an attachment's send is held two seconds while
# text goes at once: the text after an audio reached the contact first (#1124). The macro now tags
# its messages as the parts of one reply, so Whatsapp::SplitReplyOrder holds each text behind them.
RSpec.describe Macros::ExecutionService, type: :service do
  let(:channel) { create(:channel_whatsapp, sync_templates: false, validate_provider_config: false) }
  let(:audio_then_text) do
    [
      { action_name: 'send_attachment', action_params: [audio_id] },
      { action_name: 'send_message', action_params: ['Ouviu o áudio?'] }
    ]
  end
  let(:account) { channel.account }
  let(:conversation) { create(:conversation, inbox: channel.inbox, account: account) }
  let(:user) { create(:user, account: account) }
  let(:macro) { create(:macro, account: account) }
  let(:audio_id) { macro.files.first.blob_id }

  before do
    create(:inbox_member, user: user, inbox: conversation.inbox)
    macro.files.attach(io: Rails.root.join('spec/assets/sample.mp3').open, filename: 'sample.mp3', content_type: 'audio/mpeg')
    macro.save!
  end

  def run_macro(actions)
    macro.update!(actions: actions)
    described_class.new(macro, conversation, user).perform
    conversation.messages.outgoing.where(private: false).order(:id).last(actions.size)
  end

  def split_of(message)
    message.content_attributes[Whatsapp::SplitReplyOrder::KEY]
  end

  it 'holds the text that follows an audio until the audio is sent' do
    audio, text = run_macro(audio_then_text)

    expect(split_of(audio)).to include('part' => 0, 'parts' => 2)
    expect(split_of(text)).to include('id' => split_of(audio)['id'], 'part' => 1, 'parts' => 2)
    expect(Whatsapp::SplitReplyOrder.wait?(text)).to be(true)

    audio.update!(source_id: 'wamid.audio')
    expect(Whatsapp::SplitReplyOrder.wait?(text.reload)).to be(false)
  end

  it 'gives each run of the macro its own reply' do
    first_audio, = run_macro(audio_then_text)
    second_audio, = run_macro(audio_then_text)

    expect(split_of(second_audio)['id']).not_to eq(split_of(first_audio)['id'])
  end

  it 'leaves a macro that sends one message, and its private notes, untagged' do
    run_macro([
                { action_name: 'add_private_note', action_params: ['Nota'] },
                { action_name: 'send_message', action_params: ['Oi'] }
              ])

    expect(conversation.messages.where(private: false).last.content_attributes).not_to have_key('split_reply')
    expect(conversation.messages.where(private: true).last.content_attributes).not_to have_key('split_reply')
  end

  # A position given to a message that was never created would hold every later text until the
  # ceiling, waiting for a part that never comes.
  it 'gives no position to an action that sent nothing' do
    foreign_blob = create(:message, :with_attachment).attachments.first.file.blob
    first, second = run_macro([
                                { action_name: 'send_attachment', action_params: [foreign_blob.id] },
                                { action_name: 'send_message', action_params: ['Primeira'] },
                                { action_name: 'send_message', action_params: ['Segunda'] }
                              ])

    expect([split_of(first)['part'], split_of(second)['part']]).to eq([0, 1])
    expect(Whatsapp::SplitReplyOrder.wait?(first)).to be(false)
  end
end

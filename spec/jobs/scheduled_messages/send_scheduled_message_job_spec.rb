require 'rails_helper'

RSpec.describe ScheduledMessages::SendScheduledMessageJob, type: :job do
  let(:account) { create(:account) }
  let(:author) { create(:user, account: account) }
  let(:inbox) { create(:inbox, account: account) }
  let(:conversation) { create(:conversation, account: account, inbox: inbox) }
  let!(:scheduled_message) { create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: author) }

  describe '#perform' do
    it 'creates message with metadata and marks as sent' do
      travel_to(3.minutes.from_now) do
        described_class.new.perform(scheduled_message.id)

        message = conversation.messages.last
        expect(message.content).to eq(scheduled_message.content)
        expect(message.additional_attributes['scheduled_message_id']).to eq(scheduled_message.id)
        expect(message.additional_attributes['scheduled_by']).to include('id' => author.id, 'type' => 'User')
        expect(scheduled_message.reload.status).to eq('sent')
      end
    end

    describe 'a file the channel cannot send together with the text' do
      let(:audio) { ['audio/mpeg', 'jingle.mp3'] }
      let(:image) { ['image/png', 'photo.png'] }

      def sent_by(channel, file, **attributes)
        conversation = create(:conversation, account: account, inbox: channel.inbox)
        type, filename = file
        blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('file'), filename: filename, content_type: type, identify: false)
        scheduled = create(:scheduled_message, account: account, inbox: channel.inbox, conversation: conversation, author: author,
                                               content: 'Listen', attachment: blob.signed_id, **attributes)
        travel_to(3.minutes.from_now) { described_class.new.perform(scheduled.id) }
        [scheduled.reload, conversation.messages.outgoing.order(:id).to_a]
      end

      def content_and_files(messages)
        messages.map { |message| [message.content, message.attachments.size] }
      end

      it 'sends an audio on WhatsApp and then the text, which waits for it' do
        channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
        scheduled, messages = sent_by(channel, audio)

        expect(content_and_files(messages)).to eq([[nil, 1], ['Listen', 0]])
        expect(messages.map { |message| message.additional_attributes['scheduled_message_id'] }).to eq([scheduled.id, scheduled.id])
        expect(scheduled).to have_attributes(status: 'sent', message: messages.first)
        travel_to(messages.last.created_at) { expect(Whatsapp::SplitReplyOrder.wait?(messages.last)).to be(true) }
      end

      it 'holds the text behind the audio when an automation scheduled them' do
        channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
        rule = create(:automation_rule, account: account)
        _, messages = sent_by(channel, audio, author: rule)

        expect(messages.map { |message| message.content_attributes['automation_rule_id'] }).to eq([rule.id, rule.id])
        travel_to(messages.last.created_at) { expect(Whatsapp::SplitReplyOrder.wait?(messages.last)).to be(true) }
      end

      it 'sends an image on TikTok and then the text' do
        _, messages = sent_by(create(:channel_tiktok, account: account), image)

        expect(content_and_files(messages)).to eq([[nil, 1], ['Listen', 0]])
      end

      it 'keeps the text on the file where the channel takes both' do
        whatsapp = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)

        expect(content_and_files(sent_by(whatsapp, image).last)).to eq([['Listen', 1]])
        expect(content_and_files(sent_by(create(:channel_widget, account: account), audio).last)).to eq([['Listen', 1]])
      end

      it 'sends one message for an audio without text, or with a template' do
        channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)

        expect(content_and_files(sent_by(channel, audio, content: nil).last)).to eq([[nil, 1]])
        # LINE refuses a push with an empty text, and tells a file on its own by the missing one.
        expect(content_and_files(sent_by(channel, audio, content: '').last)).to eq([[nil, 1]])
        template = { 'name' => 'sample_template', 'language' => 'en' }
        expect(content_and_files(sent_by(channel, audio, template_params: template).last)).to eq([['Listen', 1]])
      end

      it 'stays failed when the file failed and only the text was delivered' do
        channel = create(:channel_whatsapp, account: account, sync_templates: false, validate_provider_config: false)
        scheduled, messages = sent_by(channel, audio)
        messages.first.update!(status: :failed)
        messages.last.update!(status: :delivered)

        expect(scheduled.reload.status).to eq('failed')
      end
    end

    it 'sets automation_rule_id when author is AutomationRule' do
      automation_rule = create(:automation_rule, account: account)
      scheduled_message = create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: automation_rule)

      travel_to(3.minutes.from_now) do
        described_class.new.perform(scheduled_message.id)

        message = conversation.messages.last
        expect(message.content_attributes['automation_rule_id']).to eq(automation_rule.id)
        expect(message.additional_attributes['scheduled_by']).to include('id' => automation_rule.id, 'type' => 'AutomationRule')
      end
    end

    it 'includes template_params when present' do
      template_params = { 'name' => 'sample_template', 'language' => 'en' }
      scheduled_message = create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: author, content: nil,
                                                     template_params: template_params)

      travel_to(3.minutes.from_now) do
        described_class.new.perform(scheduled_message.id)

        expect(conversation.messages.last.additional_attributes['template_params']).to eq(template_params)
      end
    end

    it 'includes attachment when present' do
      file = Rack::Test::UploadedFile.new(Rails.root.join('spec/assets/avatar.png'), 'image/png')
      scheduled_message = create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: author, content: nil,
                                                     attachment: file)

      travel_to(3.minutes.from_now) do
        described_class.new.perform(scheduled_message.id)

        expect(conversation.messages.last.attachments.count).to eq(1)
      end
    end

    it 'marks as failed on error' do
      allow(Messages::MessageBuilder).to receive(:new).and_raise(StandardError, 'boom')

      travel_to(3.minutes.from_now) do
        described_class.new.perform(scheduled_message.id)

        expect(scheduled_message.reload.status).to eq('failed')
      end
    end

    it 'skips when not pending' do
      draft = create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: author, status: :draft,
                                         scheduled_at: nil)

      travel_to(3.minutes.from_now) do
        expect { described_class.new.perform(draft.id) }.not_to(change { conversation.messages.count })
      end
    end

    it 'skips when not due' do
      future = create(:scheduled_message, account: account, inbox: inbox, conversation: conversation, author: author,
                                          scheduled_at: 10.minutes.from_now)

      travel_to(3.minutes.from_now) do
        expect { described_class.new.perform(future.id) }.not_to(change { conversation.messages.count })
      end
    end
  end
end

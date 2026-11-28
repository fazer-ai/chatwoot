require 'rails_helper'

RSpec.describe SlackUploadsController do
  describe 'GET #show' do
    context 'when a valid blob key is provided' do
      file = Rack::Test::UploadedFile.new('spec/assets/avatar.png', 'image/png')
      blob = ActiveStorage::Blob.create_and_upload! io: file, filename: 'avatar.png'

      it 'redirects to the blob service URL' do
        get :show, params: { blob_key: blob.key }
        redirect_path = response.location
        expect(redirect_path).to match(%r{rails/active_storage/representations/redirect/.*/avatar.png})
      end
    end

    context 'when the blob key names a withheld file' do
      it 'answers the default avatar, not the file' do
        account = create(:account)
        message = create(:message, account: account, message_type: :incoming)
        attachment = message.attachments.new(account: account, file_type: :image)
        attachment.file.attach(io: Rails.root.join('spec/assets/avatar.png').open, filename: 'avatar.png', content_type: 'image/png')
        attachment.save!
        key = attachment.file.blob.key
        attachment.withhold!(create(:user, account: account, role: :administrator))

        get :show, params: { blob_key: key, sender_type: 'contact' }

        expect(response.location).to match(%r{integrations/slack/contact.png})
      end
    end

    context 'when the blob key names a thumbnail of a withheld file, before its cleanup ran' do
      it 'answers the default avatar' do
        account = create(:account)
        message = create(:message, account: account, message_type: :incoming)
        attachment = message.attachments.new(account: account, file_type: :image)
        attachment.file.attach(io: Rails.root.join('spec/assets/avatar.png').open, filename: 'avatar.png', content_type: 'image/png')
        attachment.save!
        thumb_key = attachment.file.blob.variant(resize_to_limit: [8, 8]).processed.image.blob.key
        attachment.withhold!(create(:user, account: account, role: :administrator))

        get :show, params: { blob_key: thumb_key, sender_type: 'contact' }

        expect(response.location).to match(%r{integrations/slack/contact.png})
      end
    end

    context 'when an invalid blob key is provided' do
      it 'returns contact default avatar url if the user is contact' do
        get :show, params: { key: 'invalid_key', sender_type: 'contact' }
        redirect_path = response.location
        expect(redirect_path).to match(%r{integrations/slack/contact.png})
      end

      it 'returns agent default avatar url if the user is agent' do
        get :show, params: { key: 'invalid_key', sender_type: 'user' }
        redirect_path = response.location
        expect(redirect_path).to match(%r{integrations/slack/user.png})
      end
    end

    context 'when no blob key is provided' do
      it 'returns contact default avatar url if the user is contact' do
        get :show, params: { sender_type: 'contact' }
        redirect_path = response.location
        expect(redirect_path).to match(%r{integrations/slack/contact.png})
      end

      it 'returns agent default avatar url if the user is agent' do
        get :show, params: { sender_type: 'user' }
        redirect_path = response.location
        expect(redirect_path).to match(%r{integrations/slack/user.png})
      end
    end
  end
end

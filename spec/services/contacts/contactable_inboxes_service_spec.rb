require 'rails_helper'

describe Contacts::ContactableInboxesService do
  before do
    stub_request(:post, /graph.facebook.com/)
  end

  let(:account) { create(:account) }
  let(:contact) { create(:contact, account: account, email: 'contact@example.com', phone_number: '+2320000') }
  let!(:twilio_sms) { create(:channel_twilio_sms, account: account) }
  let!(:twilio_sms_inbox) { create(:inbox, channel: twilio_sms, account: account) }
  let!(:twilio_whatsapp) { create(:channel_twilio_sms, medium: :whatsapp, account: account) }
  let!(:twilio_whatsapp_inbox) { create(:inbox, channel: twilio_whatsapp, account: account) }
  let!(:email_channel) { create(:channel_email, account: account) }
  let!(:email_inbox) { create(:inbox, channel: email_channel, account: account) }
  let!(:api_channel) { create(:channel_api, account: account) }
  let!(:api_inbox) { create(:inbox, channel: api_channel, account: account) }
  let!(:website_inbox) { create(:inbox, channel: create(:channel_widget, account: account), account: account) }
  let!(:sms_inbox) { create(:inbox, channel: create(:channel_sms, account: account), account: account) }

  describe '#get' do
    it 'returns the contactable inboxes for the contact' do
      contactable_inboxes = described_class.new(contact: contact).get

      expect(contactable_inboxes).to include({ source_id: contact.phone_number, inbox: twilio_sms_inbox })
      expect(contactable_inboxes).to include({ source_id: "whatsapp:#{contact.phone_number}", inbox: twilio_whatsapp_inbox })
      expect(contactable_inboxes).to include({ source_id: contact.email, inbox: email_inbox })
      expect(contactable_inboxes).to include({ source_id: contact.phone_number, inbox: sms_inbox })
    end

    # Replies to a group go to its membership's source_id, which only the provider records.
    describe 'for a WhatsApp group' do
      # One the group is on in, one it is off in, one that left the group, and one never in it.
      let(:whatsapp_inboxes) do
        Array.new(4) do
          create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox
        end
      end
      let(:group) do
        create(:contact, account: account, phone_number: '+5511999990001', identifier: ['120363000000000097', 'g.us'].join('@'), group_type: :group)
      end

      before do
        on, off, left, = whatsapp_inboxes
        create(:contact_inbox, contact: group, inbox: on, source_id: '120363000000000097', group_enabled: true)
        create(:contact_inbox, contact: group, inbox: off, source_id: '120363000000000097')
        create(:contact_inbox, contact: group, inbox: left, source_id: '120363000000000097').mark_group_left!
      end

      def whatsapp_rows
        described_class.new(contact: group).get.select { |row| row[:inbox].channel_type == 'Channel::Whatsapp' }
      end

      # A conversation started through an inbox lands in the group's one conversation and sends
      # through that inbox, so only one the group is on in can be offered.
      it 'offers only the inboxes the group is on in while groups are on, under the group id' do
        with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') do
          expect(whatsapp_rows).to eq([{ source_id: '120363000000000097', inbox: whatsapp_inboxes[0] }])
        end
      end

      it 'offers every number still in the group while groups are off, never through the phone' do
        expect(whatsapp_rows).to contain_exactly({ source_id: '120363000000000097', inbox: whatsapp_inboxes[0] },
                                                 { source_id: '120363000000000097', inbox: whatsapp_inboxes[1] })
      end

      # An older row an API call wrote under a phone, created after the group's own.
      it 'never offers a row under a phone, even beside the group row in the same inbox' do
        create(:contact_inbox, contact: group, inbox: whatsapp_inboxes[1], source_id: '5511999990001')

        member_rows = whatsapp_rows.select { |row| row[:inbox] == whatsapp_inboxes[1] }

        expect(member_rows).to eq([{ source_id: '120363000000000097', inbox: whatsapp_inboxes[1] }])
      end

      # An older row an API call wrote under another known group's id.
      it "never offers a row under another group's id, even when it is older than the group row" do
        create(:contact, account: account, identifier: ['120363000000000090', 'g.us'].join('@'), group_type: :group)
        group.contact_inboxes.find_by(inbox: whatsapp_inboxes[1]).destroy!
        create(:contact_inbox, contact: group, inbox: whatsapp_inboxes[1], source_id: '120363000000000090')
        create(:contact_inbox, contact: group, inbox: whatsapp_inboxes[1], source_id: '120363000000000097')

        member_rows = whatsapp_rows.select { |row| row[:inbox] == whatsapp_inboxes[1] }

        expect(member_rows).to eq([{ source_id: '120363000000000097', inbox: whatsapp_inboxes[1] }])
      end

      # Cloud takes no part in groups: its row could only point at a phone.
      it 'never offers an inbox whose provider takes no part in groups' do
        cloud = create(:channel_whatsapp, account: account, provider: 'whatsapp_cloud', validate_provider_config: false, sync_templates: false).inbox
        create(:contact_inbox, contact: group, inbox: cloud, source_id: '120363000000000097')

        expect(whatsapp_rows.pluck(:inbox)).not_to include(cloud)
      end
    end

    it 'doest not return the non contactable inboxes for the contact' do
      facebook_channel = create(:channel_facebook_page, account: account)
      facebook_inbox = create(:inbox, channel: facebook_channel, account: account)
      twitter_channel = create(:channel_twitter_profile, account: account)
      twitter_inbox = create(:inbox, channel: twitter_channel, account: account)

      contactable_inboxes = described_class.new(contact: contact).get

      expect(contactable_inboxes.pluck(:inbox)).not_to include(website_inbox)
      expect(contactable_inboxes.pluck(:inbox)).not_to include(facebook_inbox)
      expect(contactable_inboxes.pluck(:inbox)).not_to include(twitter_inbox)
    end

    context 'when api inbox is available' do
      it 'returns existing source id if contact inbox exists' do
        contact_inbox = create(:contact_inbox, inbox: api_inbox, contact: contact)

        contactable_inboxes = described_class.new(contact: contact).get
        expect(contactable_inboxes).to include({ source_id: contact_inbox.source_id, inbox: api_inbox })
      end
    end

    context 'when website inbox is available' do
      it 'returns existing source id if contact inbox exists without any conversations' do
        contact_inbox = create(:contact_inbox, inbox: website_inbox, contact: contact)

        contactable_inboxes = described_class.new(contact: contact).get
        expect(contactable_inboxes).to include({ source_id: contact_inbox.source_id, inbox: website_inbox })
      end

      it 'does not return existing source id if contact inbox exists with conversations' do
        contact_inbox = create(:contact_inbox, inbox: website_inbox, contact: contact)
        create(:conversation, contact: contact, inbox: website_inbox, contact_inbox: contact_inbox)

        contactable_inboxes = described_class.new(contact: contact).get
        expect(contactable_inboxes.pluck(:inbox)).not_to include(website_inbox)
      end
    end
  end
end

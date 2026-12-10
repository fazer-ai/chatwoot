require 'rails_helper'

# A WhatsApp group's conversation left in a real inbox is never answered there, and a phone-paired
# inbox has no 24-hour window: the conversation says why it is closed instead (#1119).
RSpec.describe Whatsapp::Groups::ReplyNotice do
  include_context 'with a group in two inboxes'

  let(:agent) { create(:user, account: account, role: :agent) }
  let(:outsider) { create(:user, account: account, role: :agent) }

  before { create(:inbox_member, user: agent, inbox: first_inbox) }

  def enable(row) = Whatsapp::Groups::Enable.new(contact_inbox: row).perform
  def context_for(user) = { user: user, account: account, account_user: AccountUser.find_by(account: account, user: user) }
  def notice(conversation, user = agent) = described_class.for(conversation, context_for(user))

  describe 'a group conversation left in a real inbox' do
    let!(:old_thread) { thread_in(first_row) }

    it 'is closed there' do
      enable(first_row)

      expect(old_thread.reload.can_reply?).to be(false)
    end

    it 'points to the group conversation when the group is on here, for whoever may open it' do
      enable(first_row)
      group_thread = system_thread

      expect(notice(old_thread.reload)).to eq(reason: 'elsewhere', thread_id: group_thread.display_id)
    end

    it 'gives no link to someone who cannot open the group conversation' do
      enable(first_row)
      system_thread
      create(:inbox_member, user: outsider, inbox: second_inbox)

      expect(notice(old_thread.reload, outsider)).to eq(reason: 'elsewhere', thread_id: nil)
    end

    it 'says the group is off here when it is' do
      enable(second_row)
      system_thread

      expect(notice(old_thread.reload)).to include(reason: 'group_off')
    end

    it "says the inbox's number left the group" do
      enable(first_row)
      first_row.mark_group_left!

      expect(notice(old_thread.reload)).to include(reason: 'number_left')
    end

    it 'says the inbox takes no part in groups after a conversion to Cloud' do
      first_inbox.channel.update_columns(provider: 'whatsapp_cloud') # rubocop:disable Rails/SkipsModelValidations

      expect(notice(old_thread.reload)).to include(reason: 'unsupported')
    end
  end

  it 'is nil for the group conversation in the system inbox' do
    enable(first_row)

    expect(notice(system_thread)).to be_nil
  end

  it 'is nil for an individual conversation' do
    contact = create(:contact, account: account)
    row = create(:contact_inbox, contact: contact, inbox: first_inbox)
    conversation = create(:conversation, account: account, inbox: first_inbox, contact: contact, contact_inbox: row)

    expect(notice(conversation)).to be_nil
  end

  it 'is nil while WhatsApp groups are off' do
    old_thread = thread_in(first_row)

    with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') { expect(notice(old_thread)).to be_nil }
  end

  describe 'the conversation payload', type: :request do
    let(:old_thread) { thread_in(first_row) }

    it 'carries the notice for the group conversation left in a real inbox' do
      enable(first_row)
      group_thread = system_thread

      get "/api/v1/accounts/#{account.id}/conversations/#{old_thread.display_id}",
          headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body['group_reply_notice']).to eq('reason' => 'elsewhere', 'thread_id' => group_thread.display_id)
    end
  end
end

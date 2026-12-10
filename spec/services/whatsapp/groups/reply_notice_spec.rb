require 'rails_helper'

# A WhatsApp group contact's conversation left in a real inbox is never answered there, and a
# phone-paired inbox has no 24-hour window: the conversation says why it is closed instead (#1119).
RSpec.describe Whatsapp::Groups::ReplyNotice do
  include_context 'with a group in two inboxes'

  let(:agent) { create(:user, account: account, role: :agent) }
  let(:outsider) { create(:user, account: account, role: :agent) }

  before { create(:inbox_member, user: agent, inbox: first_inbox) }

  def enable(row) = Whatsapp::Groups::Enable.new(contact_inbox: row).perform
  def context_for(user) = { user: user, account: account, account_user: AccountUser.find_by(account: account, user: user) }
  def notice(conversation, user = agent) = described_class.new(conversation).to_h(context_for(user))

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

    it 'says the group is off here when it is, still linking to the group conversation' do
      enable(second_row)
      group_thread = system_thread
      create(:inbox_member, user: agent, inbox: second_inbox)

      expect(notice(old_thread.reload)).to eq(reason: 'group_off', thread_id: group_thread.display_id)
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

  # SendAs.reply_open closes it by the contact, whatever the conversation's own type.
  it 'covers a conversation opened for the group contact while groups were off' do
    conversation = with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
      ConversationBuilder.new(contact_inbox: first_row, params: ActionController::Parameters.new({})).perform
    end
    enable(first_row)

    expect(conversation.reload).to have_attributes(group_type: 'individual', can_reply?: false)
    expect(described_class.reason_for(conversation)).to eq('elsewhere')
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

  it 'is pushed again to the conversation left in a real inbox when the group is switched' do
    old_thread = thread_in(first_row)
    allow(ActionCableBroadcastJob).to receive(:perform_later)

    enable(first_row)

    expect(ActionCableBroadcastJob).to have_received(:perform_later)
      .with(anything, 'conversation.updated', hash_including(id: old_thread.display_id, group_reply_reason: 'elsewhere'))
  end

  it 'carries the field with no reason while groups are off, so a merged update clears it' do
    old_thread = thread_in(first_row)

    with_modified_env(WHATSAPP_GROUPS_ENABLED: 'false') do
      expect(old_thread.push_event_data).to include(group_reply_reason: nil)
    end
  end

  it 'clears the reason in the update of a conversation that moved into the system inbox' do
    enable(first_row)

    expect(system_thread.push_event_data).to include(group_reply_reason: nil)
  end

  it 'does not push the group contact conversations outside WhatsApp inboxes on a switch' do
    api_inbox = create(:inbox, account: account)
    api_row = create(:contact_inbox, contact: group_contact, inbox: api_inbox)
    api_thread = create(:conversation, account: account, inbox: api_inbox, contact: group_contact, contact_inbox: api_row)
    allow(ActionCableBroadcastJob).to receive(:perform_later)

    enable(first_row)

    expect(ActionCableBroadcastJob).not_to have_received(:perform_later)
      .with(anything, 'conversation.updated', hash_including(id: api_thread.display_id))
  end

  it 'travels in the cable update, without the viewer-dependent link' do
    old_thread = thread_in(first_row)
    enable(first_row)

    data = old_thread.reload.push_event_data

    expect(data).to include(group_reply_reason: 'elsewhere')
    expect(data).not_to have_key(:thread_id)
  end

  describe 'the API', type: :request do
    let(:old_thread) { thread_in(first_row) }

    before { enable(first_row) }

    it 'gives the reason in the conversation payload, and nothing on other conversations' do
      other = create(:conversation, account: account, inbox: first_inbox)
      create(:inbox_member, user: agent, inbox: other.inbox) unless other.inbox == first_inbox

      get "/api/v1/accounts/#{account.id}/conversations/#{old_thread.display_id}", headers: agent.create_new_auth_token, as: :json
      expect(response.parsed_body['group_reply_reason']).to eq('elsewhere')

      get "/api/v1/accounts/#{account.id}/conversations/#{other.display_id}", headers: agent.create_new_auth_token, as: :json
      expect(response.parsed_body).not_to have_key('group_reply_reason')
    end

    it 'resolves the link for the conversation that is open' do
      group_thread = system_thread

      get "/api/v1/accounts/#{account.id}/conversations/#{old_thread.display_id}/group_reply_notice",
          headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      expect(response.parsed_body).to eq('reason' => 'elsewhere', 'thread_id' => group_thread.display_id)
    end

    it 'refuses someone who cannot open the conversation' do
      get "/api/v1/accounts/#{account.id}/conversations/#{old_thread.display_id}/group_reply_notice",
          headers: outsider.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
    end
  end
end

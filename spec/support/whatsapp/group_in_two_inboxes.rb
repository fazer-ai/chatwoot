# A WhatsApp group two Baileys inboxes of one account are in, built row by row rather than through
# the inbound handler, for the specs of what decides whether a group's messages are kept
# (Whatsapp::Groups::Admission). The group starts off in both inboxes, with no system inbox yet.
RSpec.shared_context 'with a group in two inboxes' do
  # The system inbox path, kept until the move to replicas (#1134) is rolled out everywhere.
  let(:account) { create(:account, settings: { 'whatsapp_group_replicas' => false }) }
  let(:first_inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:second_inbox) do
    create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox
  end
  let(:group_contact) { create(:contact, account: account, identifier: ['120363000000000009', 'g.us'].join('@'), group_type: :group, name: 'Equipe') }
  let(:first_row) { create(:contact_inbox, contact: group_contact, inbox: first_inbox, source_id: '120363000000000009') }
  let(:second_row) { create(:contact_inbox, contact: group_contact, inbox: second_inbox, source_id: '120363000000000009') }

  around { |example| with_modified_env(WHATSAPP_GROUPS_ENABLED: 'true') { example.run } }

  before do
    first_row
    second_row
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
  end

  # The group's row in the account's system inbox, which holds its one conversation.
  def system_row = Whatsapp::Groups::SystemInbox.row_for!(group_contact)

  # The group's conversation in the system inbox.
  def system_thread(status: :open, last_activity_at: Time.current)
    create(:conversation, account: account, inbox: system_row.inbox, contact: group_contact, contact_inbox: system_row, group_type: :group,
                          status: status, last_activity_at: last_activity_at)
  end

  # A conversation of the group contact in a real inbox, which nothing files into.
  def thread_in(row, status: :open, last_activity_at: Time.current)
    create(:conversation, account: account, inbox: row.inbox, contact: group_contact, contact_inbox: row, group_type: :group,
                          status: status, last_activity_at: last_activity_at)
  end
end

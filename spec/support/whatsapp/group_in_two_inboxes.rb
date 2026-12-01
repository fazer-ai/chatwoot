# A WhatsApp group two inboxes of one account are in, for the ownership specs
# (Whatsapp::Groups::Admission).
RSpec.shared_context 'with a group in two inboxes' do
  let(:account) { create(:account) }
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

  def thread_in(row, status: :open, last_activity_at: Time.current)
    create(:conversation, account: account, inbox: row.inbox, contact: group_contact, contact_inbox: row, group_type: :group,
                          status: status, last_activity_at: last_activity_at)
  end
end

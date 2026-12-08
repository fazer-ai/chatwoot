require 'rails_helper'

RSpec.describe 'Inbox WhatsApp Groups bulk API', type: :request do
  include ActiveJob::TestHelper

  let(:account) { create(:account) }
  let(:inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:other_inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:base_url) { "/api/v1/accounts/#{account.id}/inboxes/#{inbox.id}/whatsapp_groups" }

  let(:numbers) { (101..999).each }

  def group(name, inbox: self.inbox, enabled: false, left: false, number: nil)
    number ||= numbers.next
    jid = ["1203630000000#{number}", 'g.us'].join('@')
    contact = Contact.find_by(account: account, identifier: jid) ||
              create(:contact, account: account, identifier: jid, group_type: :group, name: name)
    create(:contact_inbox, contact: contact, inbox: inbox, source_id: "1203630000000#{number}", group_enabled: enabled,
                           group_left_at: left ? 1.day.ago : nil)
  end

  def bulk(params, user: admin)
    post "#{base_url}/bulk", params: params, headers: user.create_new_auth_token, as: :json
  end

  def status(user: admin)
    get "#{base_url}/bulk", headers: user.create_new_auth_token, as: :json
    response.parsed_body['payload']
  end

  before do
    allow(Contacts::SyncGroupJob).to receive(:perform_later)
    create(:inbox_member, user: agent, inbox: inbox)
  end

  describe 'POST bulk with dry_run' do
    it 'counts the groups the list shows that would change, leaving out those already there and those the number left' do
      group('Projeto Norte')
      group('Projeto Sul', enabled: true)
      group('Projeto Antigo', left: true)
      group('Suporte')

      bulk({ shown: true, dry_run: true })
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['count']).to eq(2)

      bulk({ shown: true, dry_run: true, q: 'projeto' })
      expect(response.parsed_body['count']).to eq(1)

      bulk({ shown: false, dry_run: true, q: 'projeto', filter: 'shown' })
      expect(response.parsed_body['count']).to eq(1)

      bulk({ shown: true, dry_run: true, filter: 'shown' })
      expect(response.parsed_body['count']).to eq(0)
    end

    it 'changes nothing' do
      row = group('Projeto Norte')

      bulk({ shown: true, dry_run: true })

      expect(row.reload).not_to be_group_enabled
      expect(enqueued_jobs.pluck(:job)).not_to include(Whatsapp::Groups::BulkJob)
    end
  end

  describe 'POST bulk' do
    it 'turns on, in the background, every group the search and filter show, and reports what changed' do
      norte = group('Projeto Norte')
      sul = group('Projeto Sul', enabled: true)
      antigo = group('Projeto Antigo', left: true)
      suporte = group('Suporte')
      elsewhere = group('Projeto Norte', inbox: other_inbox, number: norte.source_id.last(3).to_i)

      bulk({ shown: true, q: 'Projeto', filter: 'hidden' })

      expect(response).to have_http_status(:accepted)
      operation = response.parsed_body['payload']
      expect(operation).to include('shown' => true, 'status' => 'running', 'total' => 1, 'processed' => 0, 'changed' => 0)

      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect([norte, sul, antigo, suporte, elsewhere].map { |r| r.reload.group_enabled? }).to eq([true, true, false, false, false])
      expect(status).to include('id' => operation['id'], 'status' => 'done', 'total' => 1, 'processed' => 1, 'changed' => 1,
                                'changed_contact_ids' => [norte.contact_id], 'failures' => [])
    end

    it 'turns off every group the list shows, and agents of the inbox stop seeing them' do
      norte = group('Projeto Norte', enabled: true)
      sul = group('Projeto Sul', enabled: true)
      suporte = group('Suporte', enabled: true)

      bulk({ shown: false, q: 'projeto' })
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect([norte, sul, suporte].map { |r| r.reload.group_enabled? }).to eq([false, false, true])
      expect(norte.group_hidden_at).to be_present
      expect(status).to include('status' => 'done', 'changed' => 2)
    end

    it 'has the effect of the per-row toggle on each group' do
      allow(Whatsapp::Session::Registry).to receive(:groups_enabled?).and_return(true)
      norte = group('Projeto Norte')
      expect(Whatsapp::Groups::Enable).to receive(:new).with(contact_inbox: norte).and_call_original

      bulk({ shown: true })
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect(norte.reload).to be_group_enabled
      expect(Contacts::SyncGroupJob).to have_received(:perform_later).with(norte.contact, channel: inbox.channel, reroute: true)
    end

    it 'does not turn on a group the number left after the action started, nor count it' do
      norte = group('Projeto Norte')
      sul = group('Projeto Sul')

      bulk({ shown: true })
      sul.update!(group_left_at: Time.current)
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect([norte.reload.group_enabled?, sul.reload.group_enabled?]).to eq([true, false])
      expect(status).to include('status' => 'done', 'changed' => 1, 'failures' => [])
    end

    it 'names the groups it could not change and goes on with the others' do
      norte = group('Projeto Norte')
      sul = group('Projeto Sul')
      allow(Whatsapp::Groups::Enable).to receive(:new).and_call_original
      allow(Whatsapp::Groups::Enable).to receive(:new).with(contact_inbox: norte).and_raise(ActiveRecord::Deadlocked)

      bulk({ shown: true })
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect(sul.reload).to be_group_enabled
      expect(status).to include('status' => 'done', 'processed' => 2, 'changed' => 1,
                                'failures' => [{ 'contact_id' => norte.contact_id, 'name' => 'Projeto Norte' }])
    end

    it 'lets the later action win when two run at once, and stops the earlier one' do
      norte = group('Projeto Norte')
      sul = group('Projeto Sul', enabled: true)

      bulk({ shown: true })
      first = response.parsed_body['payload']['id']
      bulk({ shown: false })
      second = response.parsed_body['payload']['id']

      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect([norte.reload.group_enabled?, sul.reload.group_enabled?]).to eq([false, false])
      expect(status).to include('id' => second, 'status' => 'done')
      expect(Whatsapp::Groups::Bulk.read(first)).to include('status' => 'superseded')
    end

    it 'leaves each group as it is when the same action runs twice' do
      norte = group('Projeto Norte')

      2.times { bulk({ shown: true }) }
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect(norte.reload).to be_group_enabled
      expect(ContactInbox.where(contact_id: norte.contact_id, inbox_id: inbox.id).count).to eq(1)
    end

    it 'refuses an agent, on the action and on its progress' do
      row = group('Projeto Norte')

      bulk({ shown: true }, user: agent)
      expect(response).to have_http_status(:unauthorized)
      get "#{base_url}/bulk", headers: agent.create_new_auth_token, as: :json
      expect(response).to have_http_status(:unauthorized)

      expect(row.reload).not_to be_group_enabled
      expect(enqueued_jobs.pluck(:job)).not_to include(Whatsapp::Groups::BulkJob)
    end

    it 'refuses parameters it would otherwise reinterpret' do
      [{ shown: 'true' }, { shown: true, filter: 'all' }, { shown: true, q: ['x'] }, { shown: true, dry_run: 'yes' }].each do |params|
        bulk(params)
        expect(response).to have_http_status(:unprocessable_entity), params.inspect
      end
      expect(enqueued_jobs.pluck(:job)).not_to include(Whatsapp::Groups::BulkJob)
    end
  end

  describe 'what the admin confirmed' do
    it 'answers the groups it would change, and leaves alone one that would change and was not among them' do
      norte = group('Projeto Norte')
      bulk({ shown: true, dry_run: true })
      expect(response.parsed_body).to include('count' => 1, 'contact_ids' => [norte.contact_id])

      sul = group('Projeto Sul')
      bulk({ shown: true, contact_ids: response.parsed_body['contact_ids'] })
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect([norte.reload.group_enabled?, sul.reload.group_enabled?]).to eq([true, false])
      expect(status).to include('status' => 'done', 'changed' => 1)
    end

    it 'refuses contact ids that are not a list of integers' do
      bulk({ shown: true, contact_ids: ['1'] })
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe 'two actions on the same inbox' do
    it 'never lets an earlier action write after a later one started' do
      norte = group('Projeto Norte', enabled: true)
      earlier = Whatsapp::Groups::Bulk.start(inbox: inbox, rows: inbox.contact_inboxes, shown: false)
      Whatsapp::Groups::Bulk.start(inbox: inbox, rows: inbox.contact_inboxes, shown: true)

      expect(Whatsapp::Groups::Bulk.apply(norte, earlier)).to eq(:superseded)
      expect(norte.reload).to be_group_enabled
    end

    it 'sets as asked a group an earlier action changed after the later one started' do
      norte = group('Projeto Norte', enabled: true)

      bulk({ shown: true })
      norte.update!(group_enabled: false)
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect(norte.reload).to be_group_enabled
      expect(status).to include('status' => 'done', 'changed' => 1, 'changed_contact_ids' => [norte.contact_id])
    end
  end

  describe 'an action that cannot go on' do
    it 'answers as failed when its job cannot be queued, and another can be run' do
      group('Projeto Norte')
      allow(Whatsapp::Groups::BulkJob).to receive(:perform_later).and_raise(Redis::CannotConnectError)

      bulk({ shown: true })

      expect(response).to have_http_status(:service_unavailable)
      expect(status).to include('status' => 'failed')
    end

    it 'reports as failed an operation whose job stopped writing' do
      group('Projeto Norte')
      allow(Whatsapp::Groups::BulkJob).to receive(:perform_later)
      bulk({ shown: true })

      travel_to(11.minutes.from_now) do
        expect(status).to include('status' => 'failed')
      end
    end

    it 'counts a group as changed when its change was saved and what follows it failed' do
      norte = group('Projeto Norte', enabled: true)
      allow(Whatsapp::Groups::AudienceChange).to receive(:new).and_raise(ActiveRecord::Deadlocked)

      bulk({ shown: false })
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect(norte.reload).not_to be_group_enabled
      expect(status).to include('changed' => 1, 'changed_contact_ids' => [norte.contact_id], 'failures' => [])
    end
  end

  describe 'GET bulk' do
    it 'answers with no operation before any ran' do
      expect(status).to be_nil
      expect(response).to have_http_status(:ok)
    end
  end

  describe 'GET index with shown=false' do
    it 'lists only the groups that are off here' do
      group('Projeto Norte')
      group('Projeto Sul', enabled: true)

      get base_url, params: { shown: false }, headers: admin.create_new_auth_token

      expect(response.parsed_body['payload'].pluck('name')).to eq(['Projeto Norte'])
    end
  end
end

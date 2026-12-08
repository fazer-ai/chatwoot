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

    it 'refuses another action while one runs on the inbox, and takes the next once it ends' do
      norte = group('Projeto Norte')
      sul = group('Projeto Sul', enabled: true)

      bulk({ shown: true })
      first = response.parsed_body['payload']['id']
      bulk({ shown: false })
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq('error' => 'already_running')

      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)
      expect([norte.reload.group_enabled?, sul.reload.group_enabled?]).to eq([true, true])
      expect(status).to include('id' => first, 'status' => 'done')

      bulk({ shown: false })
      expect(response).to have_http_status(:accepted)
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)
      expect([norte.reload.group_enabled?, sul.reload.group_enabled?]).to eq([false, false])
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

  describe 'an action whose job stopped writing' do
    let(:claim_key) { format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK_RUNNING, inbox_id: inbox.id) }

    it 'is reported as stalled and lets another start, and its job then stops before writing' do
      norte = group('Projeto Norte', enabled: true)
      stalled = Whatsapp::Groups::Bulk.start(inbox: inbox, rows: inbox.contact_inboxes, shown: false)
      Redis::Alfred.delete(claim_key)
      expect(status).to include('id' => stalled['id'], 'status' => 'running', 'stalled' => true)

      bulk({ shown: false, q: 'Sul' })
      expect(response).to have_http_status(:accepted)

      expect(Whatsapp::Groups::Bulk.apply(norte, stalled)).to eq(:superseded)
      expect(norte.reload).to be_group_enabled
    end

    it 'never writes after another action started, ran and released the inbox' do
      norte = group('Projeto Norte')
      stalled = Whatsapp::Groups::Bulk.start(inbox: inbox, rows: inbox.contact_inboxes, shown: true)
      Redis::Alfred.delete(claim_key)
      bulk({ shown: false, q: 'Sul' })
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)
      expect(Redis::Alfred.get(claim_key)).to be_nil

      expect(Whatsapp::Groups::Bulk.apply(norte, stalled)).to eq(:superseded)
      expect(norte.reload).not_to be_group_enabled
    end

    it 'goes on when its job runs late and nothing else started' do
      norte = group('Projeto Norte')

      bulk({ shown: true })
      Redis::Alfred.delete(claim_key)
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect(norte.reload).to be_group_enabled
      expect(status).to include('status' => 'done', 'changed' => 1)
      expect(status).not_to have_key('stalled')
    end
  end

  describe 'a membership moved to another group before the job wrote' do
    it 'leaves it alone' do
      norte = group('Projeto Norte')
      other = create(:contact, account: account, identifier: ['120363000000999999', 'g.us'].join('@'), group_type: :group,
                               name: 'Outro')

      bulk({ shown: true })
      norte.update_columns(contact_id: other.id) # rubocop:disable Rails/SkipsModelValidations
      perform_enqueued_jobs(only: Whatsapp::Groups::BulkJob)

      expect(norte.reload).not_to be_group_enabled
      expect(status).to include('status' => 'done', 'changed' => 0)
    end
  end

  describe 'an action that cannot go on' do
    it 'answers as failed when its job cannot be queued, and another can be run' do
      group('Projeto Norte')
      allow(Whatsapp::Groups::BulkJob).to receive(:perform_later).and_raise(Redis::CannotConnectError)

      bulk({ shown: true })

      expect(response).to have_http_status(:service_unavailable)
      expect(status).to include('status' => 'failed')

      allow(Whatsapp::Groups::BulkJob).to receive(:perform_later).and_call_original
      bulk({ shown: true })
      expect(response).to have_http_status(:accepted)
    end

    it 'releases the inbox when its groups cannot be read, and another can be run' do
      group('Projeto Norte')
      calls = 0
      allow(Whatsapp::Groups::Bulk).to receive(:preview).and_wrap_original do |original, *args, **kwargs|
        raise ActiveRecord::QueryCanceled if (calls += 1) == 1

        original.call(*args, **kwargs)
      end

      bulk({ shown: true })
      expect(response).to have_http_status(:service_unavailable)

      bulk({ shown: true })
      expect(response).to have_http_status(:accepted)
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

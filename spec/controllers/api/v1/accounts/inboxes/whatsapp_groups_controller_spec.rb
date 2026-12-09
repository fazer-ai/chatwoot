require 'rails_helper'

RSpec.describe 'Inbox WhatsApp Groups API', type: :request do
  let(:account) { create(:account) }
  let(:inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:other_inbox) { create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false).inbox }
  let(:admin) { create(:user, account: account, role: :administrator) }
  let(:agent) { create(:user, account: account, role: :agent) }
  let(:group_contact) do
    create(:contact, account: account, identifier: ['120363000000000010', 'g.us'].join('@'), group_type: :group, name: 'Equipe',
                     additional_attributes: { 'group_size' => 12 })
  end
  let!(:row) { create(:contact_inbox, contact: group_contact, inbox: inbox, source_id: '120363000000000010', group_last_activity_at: 1.hour.ago) }
  let(:base_url) { "/api/v1/accounts/#{account.id}/inboxes/#{inbox.id}/whatsapp_groups" }

  before { allow(Contacts::SyncGroupJob).to receive(:perform_later) }

  describe 'GET index' do
    it "lists the inbox's groups, whether each is on here, and the other inboxes it is on in" do
      create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)
      create(:contact_inbox, contact: create(:contact, account: account), inbox: inbox)
      create(:inbox_member, user: agent, inbox: inbox)

      get base_url, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:success)
      payload = response.parsed_body['payload']
      expect(payload.size).to eq(1)
      expect(payload.first).to include('contact_id' => group_contact.id, 'name' => 'Equipe', 'size' => 12, 'shown' => false,
                                       'shown_elsewhere_count' => 1, 'shown_elsewhere' => [])
      expect(payload.first.keys).not_to include('owner_inbox', 'owner_here', 'shown_here')

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first['shown_elsewhere'])
        .to eq([{ 'id' => other_inbox.id, 'name' => other_inbox.name, 'phone_number' => other_inbox.channel.phone_number }])
    end

    it 'names each other inbox by its number, so two inboxes with the same name can be told apart' do
      twin = create(:channel_whatsapp, account: account, provider: 'baileys', validate_provider_config: false, sync_templates: false,
                                       phone_number: '+5511900000999').inbox
      twin.update!(name: other_inbox.name)
      [other_inbox, twin].each do |i|
        create(:contact_inbox, contact: group_contact, inbox: i, source_id: '120363000000000010', group_enabled: true)
      end

      get base_url, headers: admin.create_new_auth_token, as: :json

      elsewhere = response.parsed_body['payload'].first['shown_elsewhere']
      expect(elsewhere.pluck('name').uniq).to eq([other_inbox.name])
      expect(elsewhere.pluck('phone_number')).to eq([other_inbox.channel.phone_number, '+5511900000999'])
    end

    it 'counts only the inboxes the group is on in' do
      create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: false)
      row.update!(group_enabled: true)

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('shown' => true, 'shown_elsewhere_count' => 0)
    end

    it 'lists a blocked group as blocked, with its switch as it was left' do
      row.update!(group_enabled: true)
      group_contact.update!(blocked: true)

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].first).to include('shown' => true, 'blocked' => true)
    end

    it 'turns off a blocked group in the inbox it is on in' do
      row.update!(group_enabled: true)
      group_contact.update!(blocked: true)

      patch "#{base_url}/#{group_contact.id}", params: { shown: false }, headers: admin.create_new_auth_token, as: :json

      expect(response).to have_http_status(:ok)
      expect(row.reload).not_to be_group_enabled
    end

    # A group the number left cannot be turned on here, so the tab does not list it, and it comes
    # back when the number rejoins.
    it 'leaves out a group this number left, and lists it again once the number is back' do
      row.mark_group_left!

      get base_url, headers: admin.create_new_auth_token, as: :json
      expect(response.parsed_body['payload']).to eq([])

      row.reload.mark_group_rejoined!

      get base_url, headers: admin.create_new_auth_token, as: :json
      expect(response.parsed_body['payload'].pluck('contact_id')).to eq([group_contact.id])
    end

    # Written by a worker from the release before the column, during a rolling deploy.
    it 'leaves out a group marked left the old way, on the contact' do
      group_contact.update!(additional_attributes: { 'group_left' => true })

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload']).to eq([])
    end

    # Activity first, then when WhatsApp says the group was created, then when this inbox first
    # saw it (for a group whose creation is unknown), then the name.
    it 'orders by activity, then by creation, then by when the inbox first saw it, then by name' do
      same_day = 3.days.ago
      row.update!(group_last_activity_at: nil, created_at: same_day)
      group_contact.update!(name: 'Ômega', additional_attributes: {})
      add = lambda do |n, name, activity: nil, created: nil, seen: same_day|
        contact = create(:contact, account: account, identifier: ["1203630000000001#{n}", 'g.us'].join('@'), group_type: :group, name: name,
                                   additional_attributes: { 'group_created_at' => created&.to_i }.compact)
        create(:contact_inbox, contact: contact, inbox: inbox, source_id: "1203630000000001#{n}", group_last_activity_at: activity,
                               created_at: seen)
        contact
      end
      older_activity = add.call(10, 'Zeta', activity: 2.hours.ago, created: 1.day.ago)
      newer_activity = add.call(11, 'Yota', activity: 1.minute.ago)
      old_group = add.call(12, 'Xis', created: 2.years.ago)
      new_group = add.call(13, 'Vê', created: 2.days.ago)
      seen_recently = add.call(14, 'Uva', seen: 1.hour.ago)
      beta = add.call(15, 'beta')
      alpha = add.call(16, 'Alfa')

      get base_url, headers: admin.create_new_auth_token, as: :json

      expect(response.parsed_body['payload'].pluck('contact_id'))
        .to eq([newer_activity, older_activity, new_group, old_group, seen_recently, alpha, beta, group_contact].map(&:id))
    end

    it 'finds groups by name, a page at a time' do
      stub_const("#{Api::V1::Accounts::Inboxes::WhatsappGroupsController}::PER_PAGE", 1)
      group_contact.update!(name: 'Equipe Norte')
      south = create(:contact, account: account, identifier: ['120363000000000012', 'g.us'].join('@'), group_type: :group, name: 'Equipe Sul')
      create(:contact_inbox, contact: south, inbox: inbox, source_id: '120363000000000012', group_last_activity_at: 1.minute.ago)
      other = create(:contact, account: account, identifier: ['120363000000000013', 'g.us'].join('@'), group_type: :group, name: 'Diretoria')
      create(:contact_inbox, contact: other, inbox: inbox, source_id: '120363000000000013', group_last_activity_at: Time.current)

      get base_url, params: { q: 'equipe' }, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload'].pluck('contact_id')).to eq([south.id])
      expect(response.parsed_body['meta']).to include('page' => 1, 'total' => 2)

      get base_url, params: { q: 'equipe', page: 2 }, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload'].pluck('contact_id')).to eq([group_contact.id])
      expect(response.parsed_body['meta']).to include('page' => 2, 'total' => 2)
    end

    # A search is text, not a pattern: `%` and `_` match only themselves.
    it 'reads the search literally' do
      get base_url, params: { q: '%' }, headers: admin.create_new_auth_token

      expect(response.parsed_body['payload']).to eq([])
    end

    it 'lists only the groups on here when asked' do
      on = create(:contact, account: account, identifier: ['120363000000000012', 'g.us'].join('@'), group_type: :group, name: 'Ligado')
      create(:contact_inbox, contact: on, inbox: inbox, source_id: '120363000000000012', group_enabled: true)

      get base_url, params: { shown: 'true' }, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload'].pluck('contact_id')).to eq([on.id])

      get base_url, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload'].pluck('contact_id')).to contain_exactly(on.id, group_contact.id)
    end

    it 'lists the groups a page at a time, most recently active first' do
      stub_const("#{Api::V1::Accounts::Inboxes::WhatsappGroupsController}::PER_PAGE", 1)
      newer = create(:contact, account: account, identifier: ['120363000000000012', 'g.us'].join('@'), group_type: :group)
      create(:contact_inbox, contact: newer, inbox: inbox, source_id: '120363000000000012', group_last_activity_at: 1.minute.ago)

      get base_url, headers: admin.create_new_auth_token, as: :json
      expect(response.parsed_body['payload'].pluck('contact_id')).to eq([newer.id])

      get base_url, params: { page: 2 }, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload'].pluck('contact_id')).to eq([group_contact.id])

      get base_url, params: { page: 3 }, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload']).to eq([])
    end

    it 'pages 25 groups at a time' do
      26.times do |i|
        contact = create(:contact, account: account, identifier: ["1203630000001#{format('%05d', i)}", 'g.us'].join('@'), group_type: :group)
        create(:contact_inbox, contact: contact, inbox: inbox, source_id: "1203630000001#{format('%05d', i)}")
      end

      get base_url, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload'].size).to eq(25)
      expect(response.parsed_body['meta']).to include('page' => 1, 'per_page' => 25, 'total' => 27)

      get base_url, params: { page: 2 }, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload'].size).to eq(2)
    end

    # Both totals are those of the search, whatever the filter, so the tab can show them on both
    # filters. A group the number left is not counted.
    it 'counts the groups of the search, all of them and those on here' do
      row.update!(group_enabled: true)
      [['Equipe Sul', true, nil], ['Equipe Leste', false, nil], ['Equipe Oeste', true, 1.hour.ago], ['Diretoria', true, nil]]
        .each_with_index do |(name, enabled, left_at), i|
          contact = create(:contact, account: account, identifier: ["12036300000000002#{i}", 'g.us'].join('@'), group_type: :group, name: name)
          create(:contact_inbox, contact: contact, inbox: inbox, source_id: "12036300000000002#{i}", group_enabled: enabled, group_left_at: left_at)
        end

      get base_url, params: { q: 'equipe' }, headers: admin.create_new_auth_token
      expect(response.parsed_body['meta']).to include('total' => 3, 'shown_total' => 2)

      get base_url, params: { q: 'equipe', shown: 'true' }, headers: admin.create_new_auth_token
      expect(response.parsed_body['payload'].size).to eq(2)
      expect(response.parsed_body['meta']).to include('total' => 3, 'shown_total' => 2)

      get base_url, headers: admin.create_new_auth_token
      expect(response.parsed_body['meta']).to include('total' => 4, 'shown_total' => 3)
    end

    it 'refuses an agent who cannot see the inbox' do
      get base_url, headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe 'GET show' do
    # What the tab reads for one row when the modal of the other inboxes closes.
    it 'answers with one row as the list shows it' do
      create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)
      create(:inbox_member, user: agent, inbox: inbox)

      get "#{base_url}/#{group_contact.id}", headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body['payload']).to include('contact_id' => group_contact.id, 'shown' => false, 'shown_elsewhere_count' => 1)
    end

    it 'refuses an agent who cannot see the inbox' do
      get "#{base_url}/#{group_contact.id}", headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe 'POST disable_everywhere' do
    it 'turns the group off in every inbox it is on in, this one included' do
      other = create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)
      row.update!(group_enabled: true)

      post "#{base_url}/#{group_contact.id}/disable_everywhere", headers: admin.create_new_auth_token, as: :json

      expect(response).to have_http_status(:ok)
      expect([row.reload, other.reload].map(&:group_enabled?)).to all(be(false))
    end

    it 'refuses an agent' do
      create(:inbox_member, user: agent, inbox: inbox)
      row.update!(group_enabled: true)

      post "#{base_url}/#{group_contact.id}/disable_everywhere", headers: agent.create_new_auth_token, as: :json

      expect(response).to have_http_status(:unauthorized)
      expect(row.reload).to be_group_enabled
    end
  end

  describe 'PATCH update' do
    def show(value, user: admin)
      patch "#{base_url}/#{group_contact.id}", params: { shown: value }, headers: user.create_new_auth_token, as: :json
    end

    it 'shows the group in the inbox, and hides it again' do
      show(true)

      expect(response).to have_http_status(:ok)
      expect(row.reload).to be_group_enabled
      expect(response.parsed_body['payload']).to include('contact_id' => group_contact.id, 'shown' => true)

      show(false)

      expect(response).to have_http_status(:ok)
      expect(row.reload).not_to be_group_enabled
    end

    it 'turns the group on here without touching the inbox that keeps its conversation' do
      owner = create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)

      show(true)

      expect(row.reload).to be_group_enabled
      expect(owner.reload).to be_group_enabled
    end

    it 'turns the group off here and leaves it on in the other inbox' do
      owner = create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)
      row.update!(group_enabled: true)

      show(false)

      expect(response).to have_http_status(:ok)
      expect(row.reload).not_to be_group_enabled
      expect(owner.reload).to be_group_enabled
    end

    # The tab updates the row in place from this answer instead of reading the list again.
    it 'answers with the row as the list shows it, the other inboxes included' do
      create(:contact_inbox, contact: group_contact, inbox: other_inbox, source_id: '120363000000000010', group_enabled: true)

      show(true)

      expect(response.parsed_body['payload']).to include('contact_id' => group_contact.id, 'name' => 'Equipe', 'size' => 12,
                                                         'shown' => true, 'shown_elsewhere_count' => 1)
      expect(response.parsed_body['payload']['shown_elsewhere'].pluck('id')).to eq([other_inbox.id])
    end

    it 'refuses to show a group whose number left it' do
      row.mark_group_left!

      show(true)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(row.reload).not_to be_group_enabled
    end

    it 'refuses an agent' do
      create(:inbox_member, user: agent, inbox: inbox)

      show(true, user: agent)

      expect(response).to have_http_status(:unauthorized)
      expect(row.reload).not_to be_group_enabled
    end

    it 'refuses anything but a JSON boolean, and the roles it used to take' do
      ['true', 1, nil, 'owner', 'reply'].each do |value|
        show(value)

        expect(response).to have_http_status(:unprocessable_entity), "accepted #{value.inspect}"
      end
      %w[owner reply hidden reply_off].each do |role|
        patch "#{base_url}/#{group_contact.id}", params: { role: role }, headers: admin.create_new_auth_token, as: :json

        expect(response).to have_http_status(:unprocessable_entity), "accepted role #{role}"
      end
      expect(row.reload).not_to be_group_enabled
    end
  end
end

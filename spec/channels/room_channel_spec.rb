require 'rails_helper'

RSpec.describe RoomChannel do
  let!(:contact_inbox) { create(:contact_inbox) }
  let!(:account) { create(:account) }
  let!(:user) { create(:user, account: account) }

  before do
    stub_connection
  end

  it 'subscribes to a stream when pubsub_token is provided' do
    subscribe(pubsub_token: contact_inbox.pubsub_token)
    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_for(contact_inbox.pubsub_token)
  end

  it 'subscribes to a stream when pubsub_token is provided for user' do
    subscribe(user_id: user.id, pubsub_token: user.pubsub_token, account_id: account.id)
    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_for(user.pubsub_token)
    expect(subscription).to have_stream_for("account_#{account.id}")
    expect(subscription).to have_stream_for(described_class.account_user_stream(account.id, user.id))
  end

  # Bug: a Client API session .177.1 opened in the WhatsApp groups system inbox, shown there as an
  # ordinary API inbox, could go on listening after the upgrade (#1097).
  it 'refuses a contact session of the WhatsApp groups system inbox' do
    system_inbox = Whatsapp::Groups::SystemInbox.for!(account)
    session = create(:contact_inbox, inbox: system_inbox, contact: create(:contact, account: account))

    subscribe(pubsub_token: session.pubsub_token)

    expect(subscription).to be_rejected
  end

  # A dashboard from before `GET /inboxes/provider_connections` only learns a connection change
  # through the inbox cache key, which a connection change no longer moves.
  describe 'inbox refresh for a dashboard that does not read provider connections' do
    let(:cache_invalidations) do
      transmissions.select { |message| message['event'] == 'account.cache_invalidated' }
    end

    def create_whatsapp_channel(provider, on: account)
      create(:channel_whatsapp, account: on, provider: provider, validate_provider_config: false, sync_templates: false)
    end

    it 'sends that subscription alone an inbox key it cannot hold' do
      create(:inbox_member, user: user, inbox: create_whatsapp_channel('baileys').inbox)
      stored_keys = account.cache_keys

      subscribe(user_id: user.id, pubsub_token: user.pubsub_token, account_id: account.id)

      expect(cache_invalidations.size).to eq(1)
      data = cache_invalidations.first['data']
      expect(data['account_id']).to eq(account.id)
      expect(data['cache_keys']['inbox']).not_to eq(stored_keys[:inbox])
      expect(data['cache_keys'].except('inbox')).to eq(stored_keys.except(:inbox).stringify_keys)
      expect(account.reload.cache_keys).to eq(stored_keys)
    end

    # Only a session inbox has a connection that can change behind the tab's back, so an
    # account of Cloud, e-mail and widget inboxes, or one with none, has nothing to refetch.
    it 'sends nothing to a user who sees no session inbox' do
      admin = create(:user, account: account, role: :administrator)
      create_whatsapp_channel('whatsapp_cloud')
      # An API inbox whose channel row shares its id with a session channel of another account.
      foreign_session = create_whatsapp_channel('baileys', on: create(:account))
      create(:channel_api, account: account, id: foreign_session.id)

      subscribe(user_id: admin.id, pubsub_token: admin.pubsub_token, account_id: account.id)

      expect(cache_invalidations).to be_empty
    end

    it 'sends the keys to an administrator without being a member of the session inbox' do
      admin = create(:user, account: account, role: :administrator)
      create_whatsapp_channel('baileys')

      subscribe(user_id: admin.id, pubsub_token: admin.pubsub_token, account_id: account.id)

      expect(cache_invalidations.size).to eq(1)
    end

    context 'with an agent' do
      let(:agent) { create(:user, account: account, role: :agent) }
      let!(:member_channel) { create_whatsapp_channel('uazapi') }

      before { create_whatsapp_channel('native') }

      it 'sends nothing when the agent belongs to none of the session inboxes' do
        create(:inbox_member, user: agent, inbox: create_whatsapp_channel('baileys', on: create(:account)).inbox)

        subscribe(user_id: agent.id, pubsub_token: agent.pubsub_token, account_id: account.id)

        expect(cache_invalidations).to be_empty
      end

      it 'sends the keys once the agent belongs to one of them' do
        create(:inbox_member, user: agent, inbox: member_channel.inbox)

        subscribe(user_id: agent.id, pubsub_token: agent.pubsub_token, account_id: account.id)

        expect(cache_invalidations.size).to eq(1)
      end
    end

    it 'sends nothing to a dashboard that reads them' do
      create(:inbox_member, user: user, inbox: create_whatsapp_channel('baileys').inbox)

      subscribe(user_id: user.id, pubsub_token: user.pubsub_token, account_id: account.id, provider_connections: true)

      expect(cache_invalidations).to be_empty
    end

    it 'sends nothing to a widget contact' do
      subscribe(pubsub_token: contact_inbox.pubsub_token)

      expect(cache_invalidations).to be_empty
    end
  end

  it 'closes the connection once the user is removed from the account' do
    handlers = {}
    allow(described_class).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap do |channel|
        allow(channel).to receive(:stream_from) { |broadcasting, &handler| handlers[broadcasting] = handler }
      end
    end
    closed_with = nil
    connection.define_singleton_method(:close) { |**options| closed_with = options }

    subscribe(user_id: user.id, pubsub_token: user.pubsub_token, account_id: account.id)
    handlers.fetch(described_class.account_user_stream(account.id, user.id)).call({ event: 'account_user.removed' }.to_json)

    expect(closed_with).to eq(reason: 'unauthorized')
  end

  it 'does not subscribe a user to an account they no longer belong to' do
    user.account_users.find_by(account: account).destroy!

    expect { subscribe(user_id: user.id, pubsub_token: user.pubsub_token, account_id: account.id) }
      .to raise_error(ActiveRecord::RecordNotFound)
  end

  it 'sends the agent their work preferences with presence' do
    user.account_users.find_by(account: account).update!(accepts_calls: false)

    expect { subscribe(user_id: user.id, pubsub_token: user.pubsub_token, account_id: account.id) }
      .to have_broadcasted_to(user.pubsub_token).with(
        hash_including(data: hash_including(work_preferences: { 'accepts_conversations' => true, 'accepts_calls' => false }))
      )
  end

  it 'does not send work preferences to a contact' do
    expect { subscribe(pubsub_token: contact_inbox.pubsub_token) }
      .to have_broadcasted_to(contact_inbox.pubsub_token).with(hash_including(data: hash_excluding(:work_preferences)))
  end
end

# A connection change no longer moves the account's inbox cache key, and a dashboard reads the
# session connections from `GET /inboxes/provider_connections` when it loads and when its cable
# reconnects. A tab opened before that build has neither, and neither has a client that does not
# send `provider_connections: true` when it subscribes to RoomChannel, like the mobile app. Such
# a subscription is sent, to it alone, the cache keys with an inbox key it cannot hold: its inbox
# list is fetched again and shows the current connections. Nothing is written to Redis, so no
# other dashboard refetches.
#
# Only when the user sees a session inbox in the account, which is the only kind whose
# connection can change behind the tab's back. Without that check a cable restart sent every
# such client, e-mail and Cloud-only agents included, to `/inboxes` at the same moment (#1045).
# Remove once no dashboard older than the `provider_connections` param can be open.
class Whatsapp::Session::LegacyDashboardRefresh
  def self.cache_keys(account, user)
    new(account, user).cache_keys
  end

  def initialize(account, user)
    @account = account
    @user = user
  end

  # The keys to send, or nil when there is nothing a refetch could change.
  def cache_keys
    return unless sees_session_inbox?

    @account.cache_keys.merge(inbox: (Time.now.utc.to_f * 1000).to_i.to_s)
  end

  private

  # The same inboxes `GET /inboxes/provider_connections` answers for this user.
  def sees_session_inbox?
    channel_ids = visible_inboxes.where(channel_type: 'Channel::Whatsapp').select(:channel_id)
    Channel::Whatsapp.exists?(id: channel_ids, provider: Whatsapp::Session::Registry.session_family_providers)
  end

  # User#assigned_inboxes, which reads Current.account, unset on a cable subscription.
  def visible_inboxes
    account_user = @user.account_users.find_by(account_id: @account.id)
    account_user&.administrator? ? @account.inboxes : @user.inboxes.where(account_id: @account.id)
  end
end

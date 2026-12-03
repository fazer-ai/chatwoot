# The connection state of every session inbox the user can see, without the rest of the
# inbox payload. A connection change does not move the account's inbox cache key (that key
# fans a full inbox-list refetch out to every open dashboard, see
# Channel::Whatsapp#update_provider_connection!), so a dashboard reads the current state here
# when it loads and when its cable reconnects, the two moments it may have missed the
# `inbox.provider_connection_updated` event (#856).
class Api::V1::Accounts::Inboxes::ProviderConnectionsController < Api::V1::Accounts::BaseController
  def index
    inboxes = policy_scope(Current.account.inboxes).where(channel_type: 'Channel::Whatsapp').includes(:channel)
    session_inboxes = inboxes.select { |inbox| inbox.channel.session_family? }

    render json: {
      payload: session_inboxes.map do |inbox|
        { id: inbox.id, provider_connection: inbox.channel.provider_connection_data }
      end
    }
  end
end

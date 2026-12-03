# The connection state of every session inbox the user can see, without the rest of the
# inbox payload. A connection change does not move the account's inbox cache key (that key
# fans a full inbox-list refetch out to every open dashboard, see
# Channel::Whatsapp#update_provider_connection!), so a dashboard reads the current state here
# when it loads and when its cable reconnects, the two moments it may have missed the
# `inbox.provider_connection_updated` event (#856).
class Api::V1::Accounts::Inboxes::ProviderConnectionsController < Api::V1::Accounts::BaseController
  def index
    inboxes = policy_scope(Current.account.inboxes).where(channel_type: 'Channel::Whatsapp').select(:id, :channel_id)
    channels = Channel::Whatsapp.where(id: inboxes.map(&:channel_id), provider: session_providers)
                                .select(:id, :provider, :provider_connection)
                                .index_by(&:id)

    render json: { payload: connections(inboxes, channels) }
  end

  private

  def connections(inboxes, channels)
    inboxes.filter_map do |inbox|
      channel = channels[inbox.channel_id]
      next if channel.nil?

      { id: inbox.id, provider_connection: channel.provider_connection_data }
    end
  end

  def session_providers
    Channel::Whatsapp::PROVIDERS.select { |provider| Whatsapp::Session::Registry.session_family?(provider) }
  end
end

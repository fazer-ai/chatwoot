class RoomChannel < ApplicationCable::Channel
  def self.account_user_stream(account_id, user_id)
    "account_#{account_id}_user_#{user_id}"
  end

  def subscribed
    return reject if groups_system_session?

    # TODO: should we only do ensure stream  if current account is present?
    # for now going ahead with guard clauses in update_subscription and broadcast_presence
    current_user
    current_account
    ensure_stream
    update_subscription
    broadcast_presence
    refresh_inboxes_of_legacy_dashboard
  end

  def update_presence
    update_subscription
    broadcast_presence
  end

  private

  # A dashboard opened before `GET /inboxes/provider_connections` existed refetches its inbox list
  # on each subscription instead, see Whatsapp::Session::LegacyDashboardRefresh.
  def refresh_inboxes_of_legacy_dashboard
    return unless @current_account.present? && @current_user.is_a?(User)
    return if params[:provider_connections]

    cache_keys = Whatsapp::Session::LegacyDashboardRefresh.cache_keys(@current_account, @current_user)
    transmit({ event: 'account.cache_invalidated', data: { cache_keys: cache_keys, account_id: @current_account.id } }) if cache_keys
  end

  def broadcast_presence
    return if @current_account.blank?

    data = { account_id: @current_account.id, users: ::OnlineStatusTracker.get_available_users(@current_account.id) }
    if @current_user.is_a? User
      data[:contacts] = ::OnlineStatusTracker.get_available_contacts(@current_account.id)
      data[:work_preferences] = work_preferences
    end
    ActionCable.server.broadcast(pubsub_token, { event: 'presence.update', data: data })
  end

  def work_preferences
    @current_user.account_users.find_by!(account_id: @current_account.id).slice(:accepts_conversations, :accepts_calls)
  end

  def ensure_stream
    stream_from pubsub_token
    return unless @current_account.present? && @current_user.is_a?(User)

    stream_from "account_#{@current_account.id}"
    stream_from(self.class.account_user_stream(@current_account.id, @current_user.id)) { connection.close(reason: 'unauthorized') }
  end

  def update_subscription
    return if @current_account.blank?

    ::OnlineStatusTracker.update_presence(@current_account.id, @current_user.class.name, @current_user.id)
  end

  def pubsub_token
    @pubsub_token ||= params[:pubsub_token]
  end

  # A contact session of the WhatsApp groups system inbox, which .177.1 could open as an ordinary API
  # inbox (#1097): the inbox holds every group of the account, and none of it is a contact's to hear.
  def groups_system_session?
    params[:user_id].blank? && ContactInbox.joins(:inbox).exists?(pubsub_token: pubsub_token, inboxes: { whatsapp_groups_system: true })
  end

  def current_user
    @current_user ||= if params[:user_id].blank?
                        ContactInbox.find_by!(pubsub_token: pubsub_token).contact
                      else
                        User.find_by!(pubsub_token: pubsub_token, id: params[:user_id])
                      end
  end

  def current_account
    return if current_user.blank?

    @current_account ||= if @current_user.is_a? Contact
                           @current_user.account
                         else
                           @current_user.accounts.find(params[:account_id])
                         end
  end
end

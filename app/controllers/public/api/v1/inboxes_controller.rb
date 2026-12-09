class Public::Api::V1::InboxesController < PublicController
  before_action :set_inbox_channel
  before_action :set_contact_inbox
  before_action :ensure_hmac_verified
  before_action :set_conversation

  def show
    @inbox_channel = client_api_channel(params[:id])
  end

  private

  def set_inbox_channel
    return if params[:inbox_id].blank?

    @inbox_channel = client_api_channel(params[:inbox_id])
  end

  # The WhatsApp groups system inbox is an API channel no client is given (#1097): an installation
  # back from .177.1, which showed it as an ordinary API inbox, may have handed its identifier out.
  # A verified session reaches the contact's conversations in other inboxes, never one kept in the
  # WhatsApp groups system inbox (#1097).
  def client_conversations
    scope = @contact_inbox.hmac_verified? ? @contact_inbox.contact.conversations : @contact_inbox.conversations
    scope.where.not(inbox_id: Inbox.where(whatsapp_groups_system: true).select(:id))
  end

  def client_api_channel(identifier)
    ::Channel::Api.joins(:inbox).where(inboxes: { whatsapp_groups_system: false }).find_by!(identifier: identifier)
  end

  def set_contact_inbox
    return if params[:contact_id].blank?

    @contact_inbox = @inbox_channel.inbox.contact_inboxes.find_by!(source_id: params[:contact_id])
  end

  def ensure_hmac_verified
    return if @contact_inbox.blank? || !@inbox_channel.hmac_mandatory
    return if valid_contact_identifier_hash?

    render_unauthorized('HMAC failed: Invalid Identifier Hash Provided')
  end

  def valid_contact_identifier_hash?
    identifier = @contact_inbox.contact.identifier
    return false if identifier.blank?

    ContactIdentity::Verifier.new(channel: @inbox_channel, identifier: identifier, params: params).perform.verified?
  end

  def set_conversation
    return if params[:conversation_id].blank?

    @conversation = client_conversations.find_by!(display_id: params[:conversation_id])
  end
end

class Api::V1::Accounts::Conversations::ScheduledMessagesController < Api::V1::Accounts::Conversations::BaseController
  include Events::Types

  before_action :scheduled_message, only: [:update, :destroy]
  before_action :ensure_group_editor, only: [:update]
  before_action :ensure_group_canceller, only: [:destroy]

  rescue_from Whatsapp::Groups::SendAs::NotAllowed do |e|
    render json: { error: e.message }, status: :unprocessable_entity
  end

  MAX_LIMIT = 100

  def index
    authorize build_scheduled_message
    @scheduled_messages = @conversation.scheduled_messages
                                       .includes(:recurring_scheduled_message)
                                       .order(scheduled_at: :desc)
                                       .limit(MAX_LIMIT)
  end

  def create
    @scheduled_message = build_scheduled_message
    authorize @scheduled_message
    @scheduled_message.assign_attributes(scheduled_message_params)
    assign_send_as(@scheduled_message)
    @scheduled_message.save!
    dispatch_event(SCHEDULED_MESSAGE_CREATED, scheduled_message: @scheduled_message)
  end

  def update
    @scheduled_message.assign_attributes(scheduled_message_params)
    assign_send_as(@scheduled_message)
    # Validated first: the purge is final, and an edit refused after it would leave the schedule
    # without its file.
    @scheduled_message.validate!
    @scheduled_message.attachment.purge if params[:remove_attachment].present? && @scheduled_message.attachment.attached?
    @scheduled_message.save!
    dispatch_event(SCHEDULED_MESSAGE_UPDATED, scheduled_message: @scheduled_message)
  end

  def destroy
    if @scheduled_message.sent? || @scheduled_message.failed?
      return render json: { error: I18n.t('errors.scheduled_messages.cannot_delete_processed') }, status: :unprocessable_entity
    end

    scheduled_message = @scheduled_message
    scheduled_message.destroy!
    dispatch_event(SCHEDULED_MESSAGE_DELETED, scheduled_message: scheduled_message)
  end

  private

  # Before anything changes, the attachment purged or the next occurrence moved included: in a
  # WhatsApp group, whoever changes it needs access to the number it leaves through (#1050).
  def ensure_group_editor
    return if @scheduled_message.editable_by?(Current.user)

    raise Whatsapp::Groups::SendAs::NotAllowed, I18n.t('errors.whatsapp.send_as_not_allowed')
  end

  # Removing it, before its attachment goes: whoever does needs access to the number it names, while
  # the group is on or not (ScheduledGroupSendAs#cancellable_by?, #1064).
  def ensure_group_canceller
    return if @scheduled_message.cancellable_by?(Current.user)

    raise Whatsapp::Groups::SendAs::NotAllowed, I18n.t('errors.scheduled_messages.cancel_not_allowed')
  end

  def scheduled_message
    @scheduled_message ||= @conversation.scheduled_messages.find(params[:id])
    authorize @scheduled_message
  end

  def build_scheduled_message
    @conversation.scheduled_messages.new(account: Current.account, inbox: @conversation.inbox, author: Current.user)
  end

  # The number a message scheduled in a WhatsApp group leaves through, picked in the composer as
  # for a message sent now (#1050), or the author's one possible number. Kept on an edit that names
  # none, once it has one.
  def assign_send_as(record)
    return unless params.key?(:send_as_inbox_id) || record.sent_via_inbox_id.nil?

    record.assign_attributes(
      Whatsapp::Groups::SendAs.attributes_for(user: Current.user, conversation: @conversation, inbox_id: params[:send_as_inbox_id], outgoing: true)
    )
  end

  def scheduled_message_params
    params.permit(
      :content,
      :scheduled_at,
      :status,
      :attachment,
      :hold_on_reply,
      template_params: {}
    )
  end

  def dispatch_event(event_name, data)
    Rails.configuration.dispatcher.dispatch(event_name, Time.zone.now, data)
  end
end

Api::V1::Accounts::Conversations::ScheduledMessagesController.prepend_mod_with(
  'Api::V1::Accounts::Conversations::ScheduledMessagesController'
)

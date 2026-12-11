class Public::Api::V1::CsatSurveyController < PublicController
  before_action :set_conversation
  before_action :set_message

  def show; end

  def update
    if @message.csat_survey_expired?
      error = I18n.t('errors.csat_survey.expired', count: @message.inbox.csat_response_window_days)
      render json: { error: error }, status: :unprocessable_entity and return
    end

    @message.update!(message_update_params[:message])
  end

  private

  def set_conversation
    return if params[:id].blank?

    @conversation = Conversation.find_by!(uuid: params[:id])
    # A link sent for a WhatsApp group's conversation the upgrade moved into the system inbox, kept for a
    # rollback and seen by nobody: neither shown nor answered (#1142).
    raise ActiveRecord::RecordNotFound if Whatsapp::Groups::SystemInbox.system?(@conversation.inbox)
  end

  def set_message
    @message = @conversation.messages.find_by!(content_type: 'input_csat')
  end

  def message_update_params
    params.permit(message: [{ submitted_values: [:name, :title, :value, { csat_survey_response: [:feedback_message, :rating] }] }])
  end
end

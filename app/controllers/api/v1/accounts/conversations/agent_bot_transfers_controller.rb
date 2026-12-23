# Hands a conversation to an agent bot only while it is still what the caller read. An integration
# decides from a snapshot and writes a round trip later, and in between a person can take the
# conversation or resolve it: the regular assignment then removes the person, or reopens it.
#
# A route of its own, and not optional fields on `assignments`: a version without it ignores fields it
# does not know and assigns anyway, while here it answers 404 and writes nothing.
class Api::V1::Accounts::Conversations::AgentBotTransfersController < Api::V1::Accounts::Conversations::BaseController
  # Every type `current_assignee_type` can answer, so what a caller read is always a valid expectation.
  ASSIGNEE_TYPES = %w[AgentBot Captain::Assistant User].freeze
  # A resolved conversation has nothing to hand over, and assigning a bot would reopen it.
  TRANSFERABLE_STATUSES = %w[open pending snoozed].freeze

  before_action :validate_agent_bot
  before_action :validate_expectations

  def create
    # The lock re-reads the row and orders the check and the write against any other write to it.
    outcome = @conversation.with_lock { as_expected? ? assign_agent_bot : :changed }

    case outcome
    when :transferred then render json: current_state
    when :changed then render json: { error: 'conversation changed', **current_state }, status: :conflict
    else render_unknown_agent_bot
    end
  rescue CustomExceptions::Conversation::AlreadyAssigned => e
    # The inbox only lets the assignee or an administrator take it. Its usual 409 would read here as a
    # conversation that changed, and the caller would retry what can never pass.
    render json: { error: e.message }, status: :forbidden
  end

  private

  # The service looks the bot up again under the lock and writes nothing when it is gone: it can be
  # deleted after the validation, while this request waits.
  def assign_agent_bot
    assigned = Conversations::AssignmentService.new(
      conversation: @conversation,
      assignee_id: params[:agent_bot_id],
      assignee_type: 'AgentBot'
    ).perform
    assigned ? :transferred : :unknown_agent_bot
  end

  def validate_agent_bot
    return if params[:agent_bot_id].is_a?(Integer) && AgentBot.accessible_to(Current.account).exists?(id: params[:agent_bot_id])

    render_unknown_agent_bot
  end

  def render_unknown_agent_bot
    render_could_not_create_error('agent_bot_id must be the id of an agent bot of this account')
  end

  def validate_expectations
    unless TRANSFERABLE_STATUSES.include?(params[:expected_status])
      return render_could_not_create_error("expected_status must be one of #{TRANSFERABLE_STATUSES.join(', ')}")
    end
    return if expects_nobody? || expects_an_assignee?

    render_could_not_create_error('expected_assignee_type and expected_assignee_id must name the current assignee, or both be null')
  end

  # Null is an expectation, so it has to be sent: a missing key is a caller that did not say.
  def expects_nobody?
    %i[expected_assignee_type expected_assignee_id].all? { |key| params.key?(key) && params[key].nil? }
  end

  def expects_an_assignee?
    ASSIGNEE_TYPES.include?(params[:expected_assignee_type]) && params[:expected_assignee_id].is_a?(Integer)
  end

  def as_expected?
    current_state == {
      current_status: params[:expected_status],
      current_assignee_type: params[:expected_assignee_type],
      current_assignee_id: params[:expected_assignee_id]
    }
  end

  def current_state
    {
      current_status: @conversation.status,
      current_assignee_type: @conversation.assignee_type,
      current_assignee_id: @conversation.assigned_entity&.id
    }
  end
end

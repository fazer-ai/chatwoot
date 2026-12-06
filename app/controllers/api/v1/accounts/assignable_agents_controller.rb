class Api::V1::Accounts::AssignableAgentsController < Api::V1::Accounts::BaseController
  before_action :fetch_inboxes

  def index
    # TODO: Remove this opt-in once mobile clients support AI assignees in this payload.
    @include_ai_assignees = params[:include_ai_assignees].present?
    return group_assignable_agents if @group_conversation

    agent_ids = @inboxes.map do |inbox|
      authorize inbox, :show?
      member_ids = inbox.members.pluck(:user_id)
      member_ids
    end
    agent_ids = agent_ids.inject(:&)
    agents = Current.account.users.where(id: agent_ids)
    @assignable_agents = (agents + Current.account.administrators).uniq
    @agent_bots = @include_ai_assignees ? AgentBot.accessible_to(Current.account) : []
    # The fork narrows the bots offered to the ones that fit these inboxes (config/initializers/agent_bot_assignment.rb).
    @agent_bots = AgentBotAssignment::DropdownOffersNoForeignBot.offered(@agent_bots, @inboxes, Current.account)
  end

  private

  # A WhatsApp group's conversation is kept in the system inbox, which has no members: it is
  # assigned to the agents of the inboxes it is seen through (GroupAudience#assignable_agents). No
  # bot or assistant acts in a group.
  def group_assignable_agents
    authorize @group_conversation, :show?
    @inboxes = []
    @assignable_agents = @group_conversation.assignable_agents
    @agent_bots = []
  end

  def fetch_inboxes
    if params[:conversation_id].present?
      conversation = Current.account.conversations.find_by!(display_id: params[:conversation_id])
      return @group_conversation = conversation if conversation.group_audience?
    end

    @inboxes = Current.account.inboxes.find(permitted_params[:inbox_ids])
  end

  def permitted_params
    params.permit(inbox_ids: [])
  end
end

Api::V1::Accounts::AssignableAgentsController.prepend_mod_with('Api::V1::Accounts::AssignableAgentsController')

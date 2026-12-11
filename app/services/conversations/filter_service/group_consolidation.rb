# Prepended to Conversations::FilterService: a saved folder or an advanced filter that does not select
# an inbox shows each WhatsApp group once, like the ordinary list (ConversationFinder::GroupConsolidation,
# #1131), with the group counted once in its tabs. A filter on inbox keeps each replica as that inbox's
# plain conversation.
module Conversations::FilterService::GroupConsolidation
  def conversations
    return super unless consolidated_filter?

    matching = @conversations
    @conversations = Whatsapp::Groups::Consolidation.representatives(@conversations)
    page = super
    @conversations = matching
    Whatsapp::Groups::Consolidation.attach_entries(page.load, matching)
    page
  end

  private

  def set_count_for_all_conversations
    return super unless consolidated_filter?

    key = Whatsapp::Groups::Consolidation::KEY_SQL
    counts = @conversations.except(:includes, :order).pick(
      Arel.sql(ActiveRecord::Base.sanitize_sql_array(["COUNT(DISTINCT #{key}) FILTER (WHERE assignee_id = ?)", @user.id])),
      Arel.sql("COUNT(DISTINCT #{key}) FILTER (WHERE assignee_id IS NULL AND assignee_agent_bot_id IS NULL)"),
      Arel.sql("COUNT(DISTINCT #{key})")
    )
    counts ? counts.map(&:to_i) : [0, 0, 0]
  end

  def consolidated_filter?
    return @consolidated_filter if defined?(@consolidated_filter)

    @consolidated_filter = Whatsapp::Groups::Replicas.enabled?(@account) && !filter_selects_inbox?
  end

  def filter_selects_inbox?
    Array(@params[:payload]).any? { |query| query.to_h.with_indifferent_access[:attribute_key] == 'inbox_id' }
  end
end

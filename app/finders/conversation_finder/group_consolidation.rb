# Prepended to ConversationFinder: a list not filtered by inbox shows each WhatsApp group once, however
# many of its replicas the person sees (Whatsapp::Groups::Consolidation, #1131), and its tab counts
# count the group once.
module ConversationFinder::GroupConsolidation
  private

  def set_count_for_all_conversations
    return super unless consolidated_list?

    key = Whatsapp::Groups::Consolidation::KEY_SQL
    counts = @conversations.unscope(:order).pick(
      Arel.sql("COUNT(DISTINCT #{key}) FILTER (WHERE assignee_id = #{current_user.id})"),
      Arel.sql("COUNT(DISTINCT #{key}) FILTER (WHERE assignee_id IS NULL AND assignee_agent_bot_id IS NULL)"),
      Arel.sql("COUNT(DISTINCT #{key})")
    )
    counts || [0, 0, 0]
  end

  def conversations
    return super unless consolidated_list?

    matching = @conversations
    @conversations = Whatsapp::Groups::Consolidation.representatives(@conversations)
    page = super
    Whatsapp::Groups::Consolidation.attach_entries(page.load, matching)
    page
  end

  def consolidated_list?
    return @consolidated_list if defined?(@consolidated_list)

    @consolidated_list = Whatsapp::Groups::Consolidation.list?(current_account, params) &&
                         !(@conversations.limit_value || @conversations.offset_value || @conversations.eager_loading?)
  end
end

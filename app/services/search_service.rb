class SearchService # rubocop:disable Metrics/ClassLength
  pattr_initialize [:current_user!, :current_account!, :params!, :search_type!]

  def account_user
    @account_user ||= current_account.account_users.find_by(user: current_user)
  end

  def perform
    case search_type
    when 'Message'
      { messages: filter_messages }
    when 'Conversation'
      { conversations: filter_conversations }
    when 'Contact'
      { contacts: filter_contacts }
    when 'Article'
      { articles: filter_articles }
    else
      { contacts: filter_contacts, messages: filter_messages, conversations: filter_conversations, articles: filter_articles }
    end
  end

  private

  def accessable_inbox_ids
    @accessable_inbox_ids ||= @current_user.assigned_inboxes.pluck(:id)
  end

  def search_query
    @search_query ||= params[:q].to_s.strip
  end

  def filter_conversations
    conversations_query = accessible_conversations
                          .joins('INNER JOIN contacts ON conversations.contact_id = contacts.id')
                          .where("cast(conversations.display_id as text) ILIKE :search OR contacts.name ILIKE :search OR contacts.email
                            ILIKE :search OR contacts.phone_number ILIKE :search OR contacts.identifier ILIKE :search
                            OR conversations.additional_attributes->>'mail_subject' ILIKE :search", search: "%#{search_query}%")

    if current_account.feature_enabled?('advanced_search')
      conversations_query = apply_time_filter(conversations_query,
                                              'conversations.last_activity_at')
    end

    @conversations = conversations_query.order('conversations.created_at DESC')
                                        .page(params[:page])
                                        .per(15)
  end

  def filter_messages
    return @messages = Message.none.page(params[:page]).per(15) if message_query_below_minimum?

    @messages = if use_gin_search
                  filter_messages_with_gin
                elsif should_run_advanced_search?
                  advanced_search_with_fallback
                else
                  filter_messages_with_like
                end
  end

  # A term shorter than the trigram size cannot use the index on messages.content, so it walks every
  # message of the account; the operator can set a minimum (0, the default, means none).
  def message_query_below_minimum?
    minimum = GlobalConfig.get_value('MESSAGE_SEARCH_MIN_QUERY_LENGTH').to_i
    search_query.present? && search_query.length < minimum
  end

  def advanced_search_with_fallback
    visible_hits(advanced_search.load)
  rescue Faraday::Error, Searchkick::Error, OpenSearch::Transport::Transport::Error => e
    Rails.logger.warn("Elasticsearch unavailable, falling back to SQL search: #{e.message}")
    ChatwootExceptionTracker.new(e, user: current_user, account: current_account).capture_exception
    use_gin_search ? filter_messages_with_gin : filter_messages_with_like
  end

  # The index lists the inboxes a group's messages are seen through as of their last indexing,
  # and a change of who sees the group reaches it later (Whatsapp::Groups::AudienceChange), or
  # never when groups are switched off. So a hit outside the searcher's own inboxes is kept only
  # while its conversation is seen through one of them now (GroupAudience).
  def visible_hits(results)
    return results if should_skip_inbox_filtering?

    elsewhere = results.reject { |message| accessable_inbox_ids.include?(message.inbox_id) }
    return results if elsewhere.empty?

    visible = current_account.conversations.through_inboxes(accessable_inbox_ids)
                             .where(id: elsewhere.map(&:conversation_id)).pluck(:id).to_set
    results.select { |message| accessable_inbox_ids.include?(message.inbox_id) || visible.include?(message.conversation_id) }
  end

  def should_run_advanced_search?
    ChatwootApp.advanced_search_allowed? && current_account.feature_enabled?('advanced_search')
  end

  def advanced_search; end

  def filter_messages_with_gin
    base_query = message_base_query
    base_query = apply_message_filters(base_query)

    if search_query.present?
      # Use the @@ operator with to_tsquery for better GIN index utilization
      # Convert search query to tsquery format with prefix matching

      # Use this if we wanna match splitting the words
      # split_query = search_query.split.map { |term| "#{term} | #{term}:*" }.join(' & ')

      # This will do entire sentence matching using phrase distance operator
      tsquery = search_query.split.join(' <-> ')

      # Apply the text search using the GIN index
      base_query.where(Message.content_search_sql('@@ to_tsquery(:tsquery)', account_id: current_account.id), tsquery: tsquery)
                .reorder('messages.created_at DESC, messages.id DESC')
                .page(params[:page])
                .per(15)
    else
      base_query.reorder('messages.created_at DESC, messages.id DESC')
                .page(params[:page])
                .per(15)
    end
  end

  def filter_messages_with_like
    base_query = message_base_query
    base_query = apply_message_filters(base_query)
    base_query.where(Message.content_search_sql('ILIKE :search', account_id: current_account.id), search: "%#{search_query}%")
              .reorder('messages.created_at DESC, messages.id DESC')
              .page(params[:page])
              .per(15)
  end

  def message_base_query
    query = current_account.messages.where('messages.created_at >= ?', search_window_start)
    query = query.where(inbox_id: accessable_inbox_ids).or(group_messages(query)) unless should_skip_inbox_filtering?
    query = without_retired_group_threads(query) if should_skip_inbox_filtering?
    query = query.where(conversation_id: accessible_conversations.select(:id)) if restricted_conversation_access?
    query
  end

  # A WhatsApp group's messages are kept in its conversation's inbox and seen through every inbox
  # the group is on in (GroupAudience). None with groups switched off.
  def group_messages(query, inbox_ids = accessable_inbox_ids)
    return query.none unless GroupAudience.groups_enabled?

    query.where(conversation_id: current_account.conversations.group_threads_on(inbox_ids).select(:id))
  end

  def accessible_conversations
    @accessible_conversations ||= if permission_filter_required?
                                    Conversations::PermissionFilterService.new(
                                      current_account.conversations,
                                      current_user,
                                      current_account
                                    ).perform
                                  else
                                    current_account.conversations.without_retired_group_threads
                                  end
  end

  # The system conversation of a group moved to replicas is kept for a rollback only (#1134): its
  # messages are the replicas' too, and would show twice.
  def without_retired_group_threads(query)
    return query unless WhatsappGroupReplicaMigration.ready?

    query.where.not(conversation_id: Conversation.retired_group_threads.where(account_id: current_account.id).select(:id))
  end

  def permission_filter_required?
    !should_skip_inbox_filtering?
  end

  def restricted_conversation_access?
    false
  end

  def apply_message_filters(query)
    return query unless current_account.feature_enabled?('advanced_search')

    query = apply_time_filter(query, 'messages.created_at')
    query = apply_sender_filter(query)
    apply_inbox_id_filter(query)
  end

  def apply_sender_filter(query)
    sender_type, sender_id = parse_from_param(params[:from])
    return query unless sender_type && sender_id

    query.where(sender_type: sender_type, sender_id: sender_id)
  end

  def parse_from_param(from_param)
    return [nil, nil] unless from_param&.match?(/\A(contact|agent):\d+\z/)

    type, id = from_param.split(':')
    sender_type = type == 'agent' ? 'User' : 'Contact'
    [sender_type, id.to_i]
  end

  def apply_inbox_id_filter(query)
    return query if params[:inbox_id].blank?

    inbox_id = params[:inbox_id].to_i
    return query if inbox_id.zero?
    return query unless validate_inbox_access(inbox_id)

    query.where(inbox_id: inbox_id).or(group_messages(query, [inbox_id]))
  end

  def validate_inbox_access(inbox_id)
    return true if should_skip_inbox_filtering?

    accessable_inbox_ids.include?(inbox_id)
  end

  def should_skip_inbox_filtering?
    account_user.administrator? || user_has_access_to_all_inboxes?
  end

  # Not while the account keeps WhatsApp groups: the system inbox has no members, and a group that
  # is off everywhere is seen by administrators only (GroupAudience).
  def user_has_access_to_all_inboxes?
    return false if Whatsapp::Groups::SystemInbox.find(current_account)

    accessable_inbox_ids.sort == current_account.inboxes.pluck(:id).sort
  end

  def use_gin_search
    current_account.feature_enabled?('search_with_gin')
  end

  def filter_contacts
    contacts_query = current_account.contacts.where(
      "name ILIKE :search OR email ILIKE :search OR phone_number
      ILIKE :search OR identifier ILIKE :search", search: "%#{search_query}%"
    )

    contacts_query = apply_time_filter(contacts_query, 'last_activity_at') if current_account.feature_enabled?('advanced_search')

    @contacts = contacts_query.resolved_contacts(
      use_crm_v2: current_account.feature_enabled?('crm_v2')
    ).order_on_last_activity_at('desc').page(params[:page]).per(15)
  end

  def filter_articles
    articles_query = current_account.articles.text_search(search_query)
    articles_query = apply_time_filter(articles_query, 'updated_at') if current_account.feature_enabled?('advanced_search')

    @articles = articles_query.page(params[:page]).per(15)
  end

  def apply_time_filter(query, column_name)
    return query if params[:since].blank? && params[:until].blank?

    query = query.where("#{column_name} >= ?", cap_since_time(params[:since])) if params[:since].present?
    query = query.where("#{column_name} <= ?", cap_until_time(params[:until])) if params[:until].present?
    query
  end

  def search_window_start
    Limits.search_time_range_limit_days.days.ago
  end

  def cap_since_time(since_param)
    requested_time = Time.zone.at(since_param.to_i)

    # Silently cap to the search window start if requested time is too far back
    [requested_time, search_window_start].max
  end

  def cap_until_time(until_param)
    max_future = 90.days.from_now
    requested_time = Time.zone.at(until_param.to_i)

    [requested_time, max_future].min
  end
end

SearchService.prepend_mod_with('SearchService')

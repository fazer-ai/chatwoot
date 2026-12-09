class AsyncDispatcher < BaseDispatcher
  # Viewer presence is handled only by ActionCableListener via SyncDispatcher.
  # Skip the async fan-out so heartbeats do not enqueue no-op Sidekiq jobs.
  PRESENCE_EVENTS = [
    Events::Types::CONVERSATION_VIEWERS_CHANGED
  ].freeze

  def dispatch(event_name, timestamp, data)
    return if PRESENCE_EVENTS.include?(event_name)

    EventDispatcherJob.perform_later(event_name, timestamp, data)
  end

  def publish_event(event_name, timestamp, data)
    event_object = Events::Base.new(event_name, timestamp, data)
    publish(event_object.method_name, event_object)
  end

  def listeners
    [
      AutomationRuleListener.instance,
      CampaignListener.instance,
      CsatSurveyListener.instance,
      HookListener.instance,
      InstallationWebhookListener.instance,
      InternalChatListener.instance,
      NotificationListener.instance,
      ParticipationListener.instance,
      Conversations::UnreadCounts::Listener.instance,
      ReportingEventListener.instance,
      WebhookListener.instance,
      ChannelListener.instance
    ]
  end
end

AsyncDispatcher.prepend_mod_with('AsyncDispatcher')

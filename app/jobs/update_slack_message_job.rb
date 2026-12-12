class UpdateSlackMessageJob < MutexApplicationJob
  queue_as :medium
  retry_on LockAcquisitionError, wait: 1.second, attempts: 8

  def perform(message, hook)
    # Queued before the upgrade moved the conversation into the WhatsApp groups system inbox (#1142).
    return if Whatsapp::Groups::SystemInbox.system?(message.inbox)

    key = format(::Redis::Alfred::SLACK_MESSAGE_MUTEX, conversation_id: message.conversation_id, reference_id: hook.reference_id)
    with_lock(key) do
      Integrations::Slack::UpdateSlackMessageService.new(message: message, hook: hook).perform
    end
  end
end

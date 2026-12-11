class Notification::EmailNotificationJob < ApplicationJob
  queue_as :default

  def perform(notification)
    # no need to send email if notification has been read already
    return if notification.read_at.present?
    # Nor about what the recipient can no longer see (Notification#visible_to_recipient?).
    return unless notification.visible_to_recipient?

    Notification::EmailNotificationService.new(notification: notification).perform
  end
end

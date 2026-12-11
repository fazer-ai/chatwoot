# The scheduled replies of a group follow its conversation when it moves to replicas and back
# (Whatsapp::Groups::ReplicaMigration, its Rollback and Whatsapp::Groups::ReplicaCatchUpJob).
#
# Forward, what is still to be sent (a draft, a pending or held reply, a draft or active series) goes to
# the replica of the number it was going to send through (`sent_via_inbox_id`), or of its own inbox: a
# replica answers only through its own number. With no replica for that number (the group is off there)
# it stays where it is and fails as it would have. What was already sent stays with the system
# conversation, beside the message it produced.
#
# Back, everything the replicas hold returns to the system conversation, sending through the number of
# the replica it came from.
#
# Written past the model callbacks and validations: the reply is the same, only the conversation it
# answers in moves.
class Whatsapp::Groups::ReplicaMigration::Schedules
  OPEN = {
    ScheduledMessage => %i[draft pending held],
    RecurringScheduledMessage => %i[draft active]
  }.freeze

  # `replicas` are the conversations the group's history went to, any number per inbox: the latest of
  # each inbox takes the schedules.
  def forward(threads, replicas)
    latest = replicas.group_by(&:inbox_id).transform_values { |same_inbox| same_inbox.max_by(&:id) }
    return if latest.empty?

    OPEN.each do |model, statuses|
      model.where(conversation_id: threads.map(&:id), status: statuses).find_each { |schedule| send_forward(schedule, latest) }
    end
  end

  def back(replica_ids, thread)
    OPEN.each_key do |model|
      model.where(conversation_id: replica_ids).find_each do |schedule|
        schedule.update_columns(conversation_id: thread.id, inbox_id: thread.inbox_id, # rubocop:disable Rails/SkipsModelValidations
                                sent_via_inbox_id: schedule.sent_via_inbox_id || schedule.inbox_id)
      end
    end
  end

  private

  def send_forward(schedule, latest)
    replica = latest[schedule.sent_via_inbox_id || schedule.inbox_id]
    schedule.update_columns(conversation_id: replica.id, inbox_id: replica.inbox_id) if replica # rubocop:disable Rails/SkipsModelValidations
  end
end

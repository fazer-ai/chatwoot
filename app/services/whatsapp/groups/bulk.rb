# Turns on or off, in one inbox, the groups an administrator selected on its Groups tab (those
# checked by hand, or every group of a search and filter), one group at a time through the same
# services as the row's switch (Whatsapp::Groups::Enable and Disable), so each group changes exactly
# as if it had been switched by hand. Groups the number left are never listed, and groups already on
# or off as asked are not changed nor counted. The work runs
# in Whatsapp::Groups::BulkJob, and its progress is kept in Redis for a day, so the tab can show it
# again after the page was left.
#
# The groups are read when the action starts: a search selected whole covers the groups it finds
# then, not the ones it found when it was selected.
#
# An inbox runs one bulk action at a time. The one running holds a claim its job renews before each
# group, under the group's lock, where the change is written; another is refused while the claim is
# held. A job that stops writing (a worker killed, a queue stalled) lets the claim expire, and the
# action is reported as stalled: another can then start, and the stalled job, if it ever runs again,
# stops before writing anything unless it is still the inbox's current action.
#
# The job is given each membership with the group it belonged to when the action started, and
# skips one that belongs to another group by the time it writes (a contact merge moves memberships).
class Whatsapp::Groups::Bulk
  TTL = 1.day.to_i
  CLAIM_TTL = 10.minutes.to_i

  class << self
    # The groups the action would change, in the tab's order.
    def preview(rows, shown:)
      rows.where(contact_inboxes: { group_enabled: !shown })
    end

    # Starts the action on the groups of `rows` it would change. Nil when another action holds the
    # inbox.
    def start(inbox:, rows:, shown:)
      operation = new_operation(inbox, shown)
      return unless acquire(operation)

      prepare(operation, rows)
    end

    # The inbox's last action, `stalled` when it is still running and its job let the claim expire.
    def current(inbox)
      id = Redis::Alfred.get(current_key(inbox.id))
      operation = id && read(id)
      return operation unless operation && operation['status'] == 'running'

      operation.merge('stalled' => Redis::Alfred.get(running_key(inbox.id)) != operation['id'])
    end

    def read(id)
      raw = Redis::Alfred.get(format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK, id: id))
      raw && JSON.parse(raw)
    end

    def write(operation)
      Redis::Alfred.set(format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK, id: operation['id']), operation.to_json, ex: TTL)
    end

    # Renews the operation's claim on the inbox. An expired one is taken back only while the
    # operation is still the inbox's current one, so a stalled job never writes after another action
    # started, ran and released the inbox. False otherwise.
    def claim(operation)
      key = running_key(operation['inbox_id'])
      current = current_key(operation['inbox_id'])
      Redis::Alfred.with do |conn|
        conn.watch(key, current) do
          holder = conn.get(key)
          if holder == operation['id'] || (holder.nil? && conn.get(current) == operation['id'])
            conn.multi { |transaction| transaction.set(key, operation['id'], ex: CLAIM_TTL) }.present?
          else
            conn.unwatch
            false
          end
        end
      end
    end

    def release(operation)
      Redis::Alfred.delete_if_equals(running_key(operation['inbox_id']), operation['id'])
    end

    # Turns the group of `row` on or off as the operation asks, under the group's lock: :superseded
    # when the operation lost its claim, true when the group changed, false when it was already as
    # asked, the number left it, or the membership now belongs to another group than `contact_id`.
    def apply(row, operation, contact_id: row.contact_id)
      Whatsapp::Groups::SystemInbox.under_group_lock(row.contact) do
        next :superseded unless claim(operation)

        row.reload
        next false unless row.contact_id == contact_id

        change(row, operation['shown'], contact_id)
      end
    end

    private

    def new_operation(inbox, shown)
      {
        'id' => SecureRandom.uuid, 'inbox_id' => inbox.id, 'shown' => shown, 'status' => 'running',
        'total' => 0, 'processed' => 0, 'changed' => 0, 'changed_contact_ids' => [], 'failures' => [],
        'started_at' => Time.current.iso8601, 'finished_at' => nil
      }
    end

    # Takes the inbox for a new operation, only when no other holds it.
    def acquire(operation)
      Redis::Alfred.set(running_key(operation['inbox_id']), operation['id'], nx: true, ex: CLAIM_TTL)
    end

    # The operation as the inbox's current one, the memberships with the group each belongs to now,
    # then the job. An operation that could not get this far would hold the inbox with nothing
    # behind it: it is answered as failed and the inbox released, so the admin can run it again.
    def prepare(operation, rows)
      write(operation)
      Redis::Alfred.set(current_key(operation['inbox_id']), operation['id'], ex: TTL)
      pairs = preview(rows, shown: operation['shown']).pluck('contact_inboxes.id', 'contact_inboxes.contact_id')
      operation['total'] = pairs.size
      write(operation)
      Whatsapp::Groups::BulkJob.perform_later(operation['id'], pairs)
      operation
    rescue StandardError => e
      Rails.logger.warn("[whatsapp groups bulk] #{operation['id']} not started: #{e.class}: #{e.message}")
      operation['status'] = 'failed'
      operation['finished_at'] = Time.current.iso8601
      release(operation)
      write(operation)
      operation
    end

    # `contact_id` is checked again where the switch is written, under the row's lock, since a
    # contact merge does not take the group's lock.
    def change(row, shown, contact_id)
      return false if row.group_left? || row.group_enabled? == shown

      if shown
        Whatsapp::Groups::Enable.new(contact_inbox: row, contact_id: contact_id).perform
      else
        Whatsapp::Groups::Disable.new(contact_inbox: row, contact_id: contact_id).tap(&:perform).changed?
      end
    rescue Whatsapp::Groups::Enable::NotAMember
      false
    end

    def current_key(inbox_id)
      format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK_CURRENT, inbox_id: inbox_id)
    end

    def running_key(inbox_id)
      format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK_RUNNING, inbox_id: inbox_id)
    end
  end
end

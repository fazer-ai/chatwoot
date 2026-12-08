# Turns on or off, in one inbox, every group its Groups tab lists under a search and filter, one
# group at a time through the same services as the row's switch (Whatsapp::Groups::Enable and
# Disable), so each group changes exactly as if it had been switched by hand. Groups the number left
# are never listed, and groups already on or off as asked are not changed nor counted. The work runs
# in Whatsapp::Groups::BulkJob, and its progress is kept in Redis for a day, so the tab can show it
# again after the page was left.
#
# The tab counts first (`preview`) and the action changes only the groups the admin confirmed: one
# that would change and was not among them (shown on its own meanwhile) is left alone.
#
# An inbox runs one bulk action at a time. The one running holds a claim its job renews before each
# group, under the group's lock, where the change is written; another is refused while the claim is
# held. A job that stops writing (a worker killed, a queue stalled) lets the claim expire, and the
# action is reported as stalled: another can then start, and the stalled job, if it ever runs again,
# finds the claim taken and stops before writing anything.
class Whatsapp::Groups::Bulk
  TTL = 1.day.to_i
  CLAIM_TTL = 10.minutes.to_i

  class << self
    # The groups the action would change, in the tab's order.
    def preview(rows, shown:)
      rows.where(contact_inboxes: { group_enabled: !shown })
    end

    # Starts the action on the groups it would change, limited to `confirmed` (the contact ids the
    # admin was shown) when given. Nil when another action holds the inbox.
    def start(inbox:, rows:, shown:, confirmed: nil)
      operation = new_operation(inbox, shown)
      return unless claim(operation)

      targets = preview(rows, shown: shown)
      targets = targets.where(contact_id: confirmed) unless confirmed.nil?
      ids = targets.pluck('contact_inboxes.id')
      operation['total'] = ids.size
      write(operation)
      Redis::Alfred.set(current_key(inbox.id), operation['id'], ex: TTL)
      enqueue(operation, ids)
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

    # Takes the inbox for the operation, or renews its claim. False when another holds it.
    def claim(operation)
      key = running_key(operation['inbox_id'])
      Redis::Alfred.with do |conn|
        conn.watch(key) do
          holder = conn.get(key)
          if holder.nil? || holder == operation['id']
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
    # asked or the number left it meanwhile.
    def apply(row, operation)
      Whatsapp::Groups::SystemInbox.under_group_lock(row.contact) do
        next :superseded unless claim(operation)

        change(row.reload, operation['shown'])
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

    # A job that could not be queued would hold the inbox with nothing behind it: the operation is
    # answered as failed and the inbox released, so the admin can run it again.
    def enqueue(operation, ids)
      Whatsapp::Groups::BulkJob.perform_later(operation['id'], ids)
      operation
    rescue StandardError => e
      Rails.logger.warn("[whatsapp groups bulk] #{operation['id']} not queued: #{e.class}: #{e.message}")
      operation['status'] = 'failed'
      operation['finished_at'] = Time.current.iso8601
      release(operation)
      write(operation)
      operation
    end

    def change(row, shown)
      return false if row.group_left? || row.group_enabled? == shown

      if shown
        Whatsapp::Groups::Enable.new(contact_inbox: row).perform
      else
        Whatsapp::Groups::Disable.new(contact_inbox: row).perform
        !row.reload.group_enabled?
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

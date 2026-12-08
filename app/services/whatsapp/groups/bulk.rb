# Turns on or off, in one inbox, every group its Groups tab lists under a search and filter, one
# group at a time through the same services as the row's switch (Whatsapp::Groups::Enable and
# Disable), so each group changes exactly as if it had been switched by hand. Groups the number left
# are never listed, and groups already on or off as asked are not changed nor counted. The work runs
# in Whatsapp::Groups::BulkJob, and its progress is kept in Redis for a day, so the tab can show it
# again after the page was left.
#
# The tab counts first (`preview`) and runs on what the admin confirmed: a group that would change
# and was not in the preview (one shown on its own meanwhile) is left alone.
#
# An inbox runs one bulk action at a time: a later one replaces the earlier, which stops before its
# next group. The check is made under the group's lock, where the change is written, so an earlier
# action never writes after a later one started; and the later one also goes through the groups
# already as it asks, under the same lock, so one an earlier action was changing when it started
# ends as the later one asked.
class Whatsapp::Groups::Bulk
  TTL = 1.day.to_i
  # A running operation not written for this long has lost its job (a worker killed mid-way).
  STALE_AFTER = 10.minutes

  class << self
    # The groups the action would change, in the tab's order.
    def preview(rows, shown:)
      rows.where(contact_inboxes: { group_enabled: !shown })
    end

    # Records the operation as the inbox's current one, then takes its groups and queues the job.
    # `confirmed`, the contact ids the admin was shown, keeps out a group that would change and was
    # not among them.
    def start(inbox:, rows:, shown:, confirmed: nil)
      operation = new_operation(inbox, shown)
      write(operation)
      Redis::Alfred.set(current_key(inbox.id), operation['id'], ex: TTL)
      ids = targets(rows, shown: shown, confirmed: confirmed)
      operation['total'] = ids.size
      write(operation)
      enqueue(operation, ids)
    end

    def current(inbox)
      id = Redis::Alfred.get(current_key(inbox.id))
      operation = id && read(id)
      operation && stale?(operation) ? operation.merge('status' => 'failed') : operation
    end

    def current?(operation)
      Redis::Alfred.get(current_key(operation['inbox_id'])) == operation['id']
    end

    def read(id)
      raw = Redis::Alfred.get(format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK, id: id))
      raw && JSON.parse(raw)
    end

    def write(operation)
      operation['updated_at'] = Time.current.iso8601
      Redis::Alfred.set(format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK, id: operation['id']), operation.to_json, ex: TTL)
    end

    # Turns the group of `row` on or off as the operation asks, under the group's lock: :superseded
    # when a later action replaced this one, true when the group changed, false when it was already
    # as asked or the number left it meanwhile.
    def apply(row, operation)
      Whatsapp::Groups::SystemInbox.under_group_lock(row.contact) do
        next :superseded unless current?(operation)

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

    # The groups already as asked go too: one an earlier action was changing as this started is
    # read again under its lock, after that change.
    def targets(rows, shown:, confirmed:)
      rows = rows.where(contact_inboxes: { group_enabled: shown }).or(rows.where(contact_id: confirmed)) unless confirmed.nil?
      rows.pluck('contact_inboxes.id')
    end

    # A job that could not be queued would leave the operation running with nothing behind it: it is
    # answered as failed, and the admin can run it again.
    def enqueue(operation, ids)
      Whatsapp::Groups::BulkJob.perform_later(operation['id'], ids)
      operation
    rescue StandardError => e
      Rails.logger.warn("[whatsapp groups bulk] #{operation['id']} not queued: #{e.class}: #{e.message}")
      operation['status'] = 'failed'
      operation['finished_at'] = Time.current.iso8601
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

    def stale?(operation)
      operation['status'] == 'running' && Time.zone.parse(operation['updated_at'].to_s).to_i < STALE_AFTER.ago.to_i
    end

    def current_key(inbox_id)
      format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK_CURRENT, inbox_id: inbox_id)
    end
  end
end

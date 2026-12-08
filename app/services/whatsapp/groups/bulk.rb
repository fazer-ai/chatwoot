# Turns on or off, in one inbox, every group its Groups tab lists under a search and filter, one
# group at a time through the same services as the row's switch (Whatsapp::Groups::Enable and
# Disable), so each group changes exactly as if it had been switched by hand. The groups are taken
# when the action starts: those the number left are never listed, and those already on or off as
# asked are left out and not counted. The work runs in Whatsapp::Groups::BulkJob, and its progress
# is kept in Redis for a day, so the tab can show it again after the page was left.
#
# An inbox runs one bulk action at a time: a later one replaces the earlier, which stops before its
# next group. So when two actions race, each group ends as the later one asked.
class Whatsapp::Groups::Bulk
  TTL = 1.day.to_i

  class << self
    # The groups `start` would change, in the tab's order.
    def targets(rows, shown:)
      rows.where(contact_inboxes: { group_enabled: !shown })
    end

    # Records the operation as the inbox's current one and queues the job.
    def start(inbox:, rows:, shown:)
      ids = targets(rows, shown: shown).pluck('contact_inboxes.id')
      operation = {
        'id' => SecureRandom.uuid, 'inbox_id' => inbox.id, 'shown' => shown, 'status' => 'running',
        'total' => ids.size, 'processed' => 0, 'changed' => 0, 'changed_contact_ids' => [], 'failures' => [],
        'started_at' => Time.current.iso8601, 'finished_at' => nil
      }
      write(operation)
      Redis::Alfred.set(current_key(inbox.id), operation['id'], ex: TTL)
      Whatsapp::Groups::BulkJob.perform_later(operation['id'], ids)
      operation
    end

    def current(inbox)
      id = Redis::Alfred.get(current_key(inbox.id))
      id && read(id)
    end

    def current?(operation)
      Redis::Alfred.get(current_key(operation['inbox_id'])) == operation['id']
    end

    def read(id)
      raw = Redis::Alfred.get(format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK, id: id))
      raw && JSON.parse(raw)
    end

    def write(operation)
      Redis::Alfred.set(format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK, id: operation['id']), operation.to_json, ex: TTL)
    end

    # Turns the group of `row` on or off as the operation asks. True when it changed; a group the
    # number left meanwhile is neither changed nor a failure.
    def apply(row, shown:)
      row.reload
      return false if row.group_left?

      if shown
        Whatsapp::Groups::Enable.new(contact_inbox: row).perform
      else
        was_on = row.group_enabled?
        Whatsapp::Groups::Disable.new(contact_inbox: row).perform
        was_on && !row.reload.group_enabled?
      end
    rescue Whatsapp::Groups::Enable::NotAMember
      false
    end

    private

    def current_key(inbox_id)
      format(Redis::RedisKeys::WHATSAPP_GROUPS_BULK_CURRENT, inbox_id: inbox_id)
    end
  end
end

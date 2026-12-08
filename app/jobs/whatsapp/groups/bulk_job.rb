# Runs a bulk change of the Groups tab (Whatsapp::Groups::Bulk) one group at a time, writing its
# progress after each, and stops when the action lost its claim on the inbox (it stalled and another
# started). A group that fails is named in the result and the others go on.
class Whatsapp::Groups::BulkJob < ApplicationJob
  queue_as :default

  def perform(operation_id, contact_inbox_ids)
    operation = Whatsapp::Groups::Bulk.read(operation_id)
    return unless operation && operation['status'] == 'running'

    run(operation, contact_inbox_ids)
  ensure
    finish(operation) if operation && operation['status'] == 'running'
  end

  private

  def run(operation, contact_inbox_ids)
    rows = ContactInbox.where(id: contact_inbox_ids).includes(:contact, :inbox).index_by(&:id)
    contact_inbox_ids.each do |id|
      row = rows[id]
      return finish(operation, 'superseded') if row && step(operation, row) == :superseded

      operation['processed'] += 1
      Whatsapp::Groups::Bulk.write(operation)
    end
    finish(operation, 'done')
  end

  def step(operation, row)
    before = enabled?(row)
    result = Whatsapp::Groups::Bulk.apply(row, operation)
    changed!(operation, row) if result == true
    result
  rescue StandardError => e
    Rails.logger.warn("[whatsapp groups bulk] #{operation['id']} contact_inbox=#{row.id}: #{e.class}: #{e.message}")
    # The change can be saved and what follows it fail (the roster sync, the audience push): the
    # group is then as asked, and listed as changed rather than as a failure.
    if before != operation['shown'] && enabled?(row) == operation['shown']
      changed!(operation, row)
    else
      operation['failures'] << { 'contact_id' => row.contact_id, 'name' => row.contact.name }
    end
  end

  # Read fresh, and nil for a row deleted meanwhile.
  def enabled?(row)
    ContactInbox.where(id: row.id).pick(:group_enabled)
  end

  def changed!(operation, row)
    operation['changed'] += 1
    operation['changed_contact_ids'] << row.contact_id
  end

  # `failed` only when the job itself broke off, so the tab does not wait on it forever. The inbox is
  # released for the next action, unless another already holds it.
  def finish(operation, status = 'failed')
    operation['status'] = status
    operation['finished_at'] = Time.current.iso8601
    Whatsapp::Groups::Bulk.write(operation)
    Whatsapp::Groups::Bulk.release(operation)
  end
end

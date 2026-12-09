# Runs a bulk change of the Groups tab (Whatsapp::Groups::Bulk) one group at a time, writing its
# progress after each, and stops when the action lost its claim on the inbox (it stalled and another
# started). A group that fails is named in the result and the others go on.
class Whatsapp::Groups::BulkJob < ApplicationJob
  queue_as :default

  # `targets` holds each membership with the group it belonged to when the action started. A job
  # Sidekiq requeued after a worker shutdown resumes at the first group it had not counted, under
  # the same targets, and the operation stays running in between.
  def perform(operation_id, targets)
    operation = Whatsapp::Groups::Bulk.read(operation_id)
    return unless operation && operation['status'] == 'running'

    run(operation, targets.drop(operation['processed']))
  rescue Sidekiq::Shutdown
    interrupted = true
    raise
  ensure
    finish(operation) if !interrupted && operation && operation['status'] == 'running'
  end

  private

  def run(operation, targets)
    rows = ContactInbox.where(id: targets.map(&:first)).includes(:contact, :inbox).index_by(&:id)
    targets.each do |id, contact_id|
      row = rows[id]
      return finish(operation, 'superseded') if row && step(operation, row, contact_id) == :superseded

      operation['processed'] += 1
      Whatsapp::Groups::Bulk.write(operation)
    end
    finish(operation, 'done')
  end

  def step(operation, row, contact_id)
    before = enabled?(row)
    result = Whatsapp::Groups::Bulk.apply(row, operation, contact_id: contact_id)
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

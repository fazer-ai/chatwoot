# Runs a bulk change of the Groups tab (Whatsapp::Groups::Bulk) one group at a time, writing its
# progress after each, and stops before the next group when a later action replaced it. A group
# that fails is named in the result and the others go on.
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
      return supersede(operation) unless Whatsapp::Groups::Bulk.current?(operation)

      row = rows[id]
      step(operation, row) if row
      operation['processed'] += 1
      Whatsapp::Groups::Bulk.write(operation)
    end
    finish(operation, 'done')
  end

  def step(operation, row)
    return unless Whatsapp::Groups::Bulk.apply(row, shown: operation['shown'])

    operation['changed'] += 1
    operation['changed_contact_ids'] << row.contact_id
  rescue StandardError => e
    Rails.logger.warn("[whatsapp groups bulk] #{operation['id']} contact_inbox=#{row.id}: #{e.class}: #{e.message}")
    operation['failures'] << { 'contact_id' => row.contact_id, 'name' => row.contact.name }
  end

  def supersede(operation)
    finish(operation, 'superseded')
  end

  # `failed` only when the job itself broke off, so the tab does not wait on it forever.
  def finish(operation, status = 'failed')
    operation['status'] = status
    operation['finished_at'] = Time.current.iso8601
    Whatsapp::Groups::Bulk.write(operation)
  end
end

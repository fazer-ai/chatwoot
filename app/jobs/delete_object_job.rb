class DeleteObjectJob < ApplicationJob
  queue_as :low

  BATCH_SIZE = 5_000

  def perform(object, user = nil, ip = nil)
    refuse_kept_inbox!(object)
    # Pre-purge heavy associations for large objects to avoid
    # timeouts & race conditions due to destroy_async fan-out.
    purge_heavy_associations(object)
    object.destroy!
    process_post_deletion_tasks(object, user, ip)
  end

  def process_post_deletion_tasks(object, user, ip); end

  private

  # The WhatsApp groups system inbox refuses its own destroy (Inbox#keep_whatsapp_groups_system_inbox), but the purge
  # below would empty it of its conversations first (#1100), so the same refusal comes before it.
  def refuse_kept_inbox!(object)
    return unless object.is_a?(Inbox) && object.kept_whatsapp_groups_system_inbox?

    raise ActiveRecord::RecordNotDestroyed.new(Inbox::KEPT_SYSTEM_INBOX_ERROR, object)
  end

  def heavy_associations
    {
      Account => %i[conversations contacts inboxes reporting_events],
      Inbox => %i[conversations contact_inboxes reporting_events]
    }.freeze
  end

  def purge_heavy_associations(object)
    klass = heavy_associations.keys.find { |k| object.is_a?(k) }
    return unless klass

    heavy_associations[klass].each do |assoc|
      next unless object.respond_to?(assoc)

      batch_destroy(object.public_send(assoc))
    end
  end

  def batch_destroy(relation)
    relation.find_in_batches(batch_size: BATCH_SIZE) do |batch|
      batch.each(&:destroy!)
    end
  end
end

DeleteObjectJob.prepend_mod_with('DeleteObjectJob')

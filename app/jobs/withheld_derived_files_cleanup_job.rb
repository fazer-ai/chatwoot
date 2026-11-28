# Deletes the stored objects of thumbnails and previews made from a withheld file. Their rows are gone
# already, inside the withholding transaction, so this works from the service name and the keys, and a
# storage error is retried with the same arguments. A key that a blob row names again is left alone.
class WithheldDerivedFilesCleanupJob < ApplicationJob
  queue_as :low
  retry_on StandardError, wait: :polynomially_longer, attempts: 10

  def perform(service_name, keys)
    service = ActiveStorage::Blob.services.fetch(service_name)
    keys.each do |key|
      next if ActiveStorage::Blob.exists?(key: key)

      service.delete(key)
      service.delete_prefixed("variants/#{key}/")
    end
  end
end

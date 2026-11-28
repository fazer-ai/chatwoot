# A withheld attachment keeps its file (Attachment#withhold!), and every address already handed out
# for it names the blob, not the attachment. These controllers resolve such an address, so they stop
# serving a withheld blob: the file stays in storage and no old link reaches it through the app. A
# storage url that one of them already redirected to is the storage service's own signed url, and it
# lasts until it expires (ActiveStorage.service_urls_expire_in, 5 minutes by default): changing the
# blob's key to cut it short would move the evidence.
module WithheldBlobRefusal
  extend ActiveSupport::Concern

  included do
    before_action :refuse_withheld_blob
  end

  private

  # One read, after the blob was loaded: the blob must still exist and not be withheld. A request that
  # loaded it just before a withholding was destroyed (and its blob row with it) is refused too.
  def refuse_withheld_blob
    head :not_found unless @blob && AttachmentWithholding.blob_servable?(@blob.id)
  end
end

Rails.application.config.to_prepare do
  [
    ActiveStorage::Blobs::RedirectController,
    ActiveStorage::Blobs::ProxyController,
    ActiveStorage::Representations::RedirectController,
    ActiveStorage::Representations::ProxyController
  ].each do |controller|
    controller.include(WithheldBlobRefusal) unless controller < WithheldBlobRefusal
  end
end

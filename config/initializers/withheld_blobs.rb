# A withheld attachment keeps its file (Attachment#withhold!), and every address already handed out
# for it names the blob, not the attachment. These controllers resolve such an address, so they stop
# serving a withheld blob: the file stays in storage and no old link reaches it through the app. A
# storage url that one of them already redirected to is the storage service's own signed url, and it
# lasts until it expires (ActiveStorage.service_urls_expire_in, 5 minutes by default): changing the
# blob's key to cut it short would move the evidence.
module WithheldBlobRefusal
  extend ActiveSupport::Concern

  included do
    # Right after the blob is resolved, before a representation is processed: an old thumbnail address
    # must not read the withheld original to make a variant.
    if method_defined?(:set_representation, false) || private_method_defined?(:set_representation)
      skip_before_action :set_representation
      before_action :refuse_withheld_blob
      before_action :set_representation
    else
      before_action :refuse_withheld_blob
    end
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

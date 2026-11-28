# A withheld attachment keeps its file (Attachment#withhold!), and every address already handed out
# for it names the blob, not the attachment. These controllers resolve such an address, so they stop
# serving a blob marked withheld: the file stays in storage and no old link reaches it.
module WithheldBlobRefusal
  extend ActiveSupport::Concern

  included do
    before_action :refuse_withheld_blob
  end

  private

  def refuse_withheld_blob
    head :not_found if @blob&.metadata&.dig(AttachmentWithholding::WITHHELD_BLOB_KEY)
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

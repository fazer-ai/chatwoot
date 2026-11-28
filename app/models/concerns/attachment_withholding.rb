# An attachment taken out of its conversation on purpose, keeping the file. See #withhold!.
module AttachmentWithholding
  extend ActiveSupport::Concern

  WITHHELD_META_KEY = 'withheld'.freeze

  def withheld?
    meta.to_h.key?(WITHHELD_META_KEY)
  end

  # Takes the file out of the conversation and keeps it. `detach` deletes only the link between the
  # attachment and its blob: the blob and the stored object stay on every storage service, so the
  # file can still be handed to an authority, and only a deliberate purge of the blob deletes it.
  # The record names the blob and its checksum, the one way back to the file once the link is gone.
  # Returns false when the attachment was already withheld, which leaves the first record as it was.
  def withhold!(actor)
    with_lock do
      next false if withheld?

      blob = file.attached? ? file.blob : nil
      update!(meta: meta.to_h.merge(WITHHELD_META_KEY => withheld_record(actor, blob)))
      file.detach if blob
      true
    end
  end

  private

  # Nothing that came from the file goes out: no url (an external one included), and none of the
  # meta an integration wrote about its content, such as a transcription or a description.
  def withheld_event_data
    base_data.merge(
      meta: meta.slice(WITHHELD_META_KEY),
      withheld: true,
      data_url: '',
      thumb_url: ''
    )
  end

  def withheld_record(actor, blob)
    {
      'at' => Time.current.iso8601,
      'by_type' => actor.class.polymorphic_name,
      'by_id' => actor.id,
      'blob_id' => blob&.id,
      'checksum' => blob&.checksum
    }
  end
end

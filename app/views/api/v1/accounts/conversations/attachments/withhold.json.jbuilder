json.merge! @attachment.push_event_data || {}
# The record goes only to the caller that withheld the file, never into the payloads the contact sees.
# It is gone when someone destroyed it on purpose (and the file with it): the attachment stays withheld.
json.withholding do
  json.withheld_at @attachment.withheld_at
  if (withholding = @attachment.withholding)
    json.extract! withholding, :withheld_by_type, :withheld_by_id, :blob_id, :original_blob_id, :checksum, :original_file_type
  end
end

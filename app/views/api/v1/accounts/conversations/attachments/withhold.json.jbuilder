json.merge! @attachment.push_event_data || {}
# The record goes only to the caller that withheld the file, never into the payloads the contact sees.
json.withholding do
  json.withheld_at @attachment.withheld_at
  json.extract! @attachment.withholding, :withheld_by_type, :withheld_by_id, :blob_id, :checksum, :original_file_type
end

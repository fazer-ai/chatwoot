json.merge! @attachment.push_event_data || {}
# The record goes only to the caller that withheld the file, never into the payloads the contact sees.
json.withheld_record @attachment.withheld_record

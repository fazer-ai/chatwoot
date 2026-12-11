# ActionCableBroadcastJob for contact sessions of the Client API, which get the contact's copy of a
# conversation (see ActionCableListener#broadcast_to_client_sessions). The parent's refresh keeps
# the keys it was handed, which narrows the top level but not what is nested in it: the messages
# embed the conversation's assignee. So the refreshed payload is narrowed again.
#
# A conversation of the WhatsApp groups system inbox reaches no contact session, as
# ActionCableListener leaves it out when it queues the job. Checked again on the conversation as it is
# when the job runs (ActionCableBroadcastJob::HIDDEN): a job queued before an old conversation became a
# group's (as .177.1 can leave them, Whatsapp::Groups::HistoryMerge) would otherwise refresh it and
# send the group's history to that session (#1097).
class ContactSessionBroadcastJob < ActionCableBroadcastJob
  private

  def refreshed_data(conversation, event_name, data)
    Conversations::EventDataPresenter.contact_slice(super).merge(account_id: data[:account_id])
  end
end

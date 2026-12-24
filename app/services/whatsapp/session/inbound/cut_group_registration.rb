# What the import still does for a group whose archive the history window cut
# (Handlers::HistorySync#group_seen): the group goes on the inbox's list, named when it had no
# name and dated by when it last spoke, as the archive itself would have left it
# (HistoryImporter#record_group_message). Nothing of what was cut is filed.
module Whatsapp::Session::Inbound::CutGroupRegistration
  private

  def register_cut_group
    return if group_seen.nil? || !handles_groups?

    group = Whatsapp::Session::Model::Address.from_h(group_seen[:chat])
    inbound::Locks.with_chat_lock(inbox, [group.id], ttl: inbound::Locks::IMPORT_CHAT_LOCK_TTL, defer_to_waiters: true) do
      inbound::GroupResolver.new(inbox: inbox, group: group, subject: subject_for(group))
                            .admission.record_activity!(at: Time.zone.at(group_seen[:timestamp] / 1000.0))
    end
  end
end

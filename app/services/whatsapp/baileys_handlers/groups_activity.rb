module Whatsapp::BaileysHandlers::GroupsActivity
  include Whatsapp::BaileysHandlers::Concerns::GroupEventHelper
  include GroupConversationHandler

  private

  # The provider reports activity in groups whose messages it is not forwarding. Recorded on
  # the group's row for this inbox, which is what lists the group in the inbox's Groups tab,
  # and nothing else unless this inbox owns the group: a hidden group has no thread to bump,
  # and with groups turned off nothing is recorded at all.
  def process_groups_activity
    return unless Whatsapp::Providers::WhatsappBaileysService.groups_enabled?

    activities = processed_params[:data]
    return if activities.blank?

    activities.each do |activity|
      jid = activity[:jid]
      next if jid.blank?

      with_contact_lock(jid) { record_group_activity(jid) }
    end
  end

  def record_group_activity(jid)
    group_contact_inbox = find_or_create_group_contact_inbox_by_jid(jid)
    conversation = group_event_conversation(group_contact_inbox)
    return if conversation.nil?

    Contacts::SyncGroupJob.perform_later(group_contact_inbox.contact, soft: true)
    conversation.update_columns(last_activity_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    conversation.dispatch_conversation_updated_event
  end
end

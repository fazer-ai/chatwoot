# Common ground for every inbound handler: what the event is about, and the four
# answers a handler may give.
#
#   :handled   the event changed something
#   :ignored   the event is not actionable here (disabled capability, unknown chat...)
#   :duplicate the event had already been processed
#   :deferred  the message this event is about is not stored yet
#
# `:deferred` is about delivery order. An HTTP webhook can run an edit before the message
# it edits, so its job retries. The connector delivers a session's events in order, but a
# history slice is filed by a job of its own, so a target can still be waiting for its
# import: the consumer hands the event to Whatsapp::Session::DeferredEventJob, which tries
# again for a while and then drops it.
class Whatsapp::Session::Inbound::Handlers::Base
  attr_reader :channel, :event, :instance

  # `instance` is the provider instance the event was authenticated against, when the
  # transport can tell. Only the connection record can act on it (the writer compares it
  # inside the row lock); for everything else the dispatcher's check is the whole fence.
  def initialize(channel:, event:, instance: nil)
    @channel = channel
    @event = event
    @instance = instance
  end

  def perform
    raise NotImplementedError, "#{self.class} must implement #perform"
  end

  private

  # Resolved on every call, never held in a constant. Both are implicit namespaces (no
  # `model.rb`, no `inbound.rb`), so a constant here captures a module object that a
  # reload strips of its autoloads, and every handler inheriting it then raises
  # `uninitialized constant` on the first lookup through it. Asking for the full path
  # each time is what makes the tree survive a reload.
  def model = Whatsapp::Session::Model
  def inbound = Whatsapp::Session::Inbound

  def payload = event.payload
  def inbox = channel.inbox
  def account = inbox.account

  def capability?(capability)
    channel.session_capabilities.include?(capability.to_s)
  end

  # Chats Chatwoot has no representation for. The connector already drops most of them,
  # but a hosted API forwards everything its instance sees.
  def ignorable_chat?(address)
    address.blank? || address.ignorable?
  end

  def find_message(source_id) = find_messages(source_id).first

  # A shared-contact payload is stored as one row per card, all carrying the provider's
  # single id, which is how the Baileys layer and the Cloud provider store it too.
  # Anything mutating a message by that id therefore has to reach every row, or a revoke
  # takes one card off the screen and leaves the rest of the share behind.
  # For a group, the group's one conversation in the account's system inbox, where every message
  # is filed whichever member delivered it: an edit, a revoke or a reaction that reaches this inbox
  # names it by id all the same.
  def find_messages(source_id)
    return Message.none if source_id.blank?

    own = own_messages(source_id)
    return own unless relay_lookup?

    admission = group_admission
    return own if admission&.system_row.nil?

    # A message filed in this inbox's replica while the group was held by the system inbox stays
    # there, and its edits and revokes still find it.
    group = group_messages(admission, source_id)
    group.exists? ? group : own
  end

  def own_messages(source_id)
    inbox.messages.where(source_id: kept_source_ids([source_id])).order(:id)
  end

  # The ids an event names, each as the one its message is stored under: a photo or video sent in
  # HD arrives in a 1:1 chat under two ids and is one message (Whatsapp::Session::Inbound::HdPair).
  # A group's are left as they are, since nothing in a 1:1 chat may say where they lead.
  def kept_source_ids(source_ids)
    return source_ids if payload.try(:chat)&.group?

    inbound::HdPair.surviving_ids(inbox, source_ids)
  end

  def group_messages(admission, source_id)
    admission.group_messages.where(source_id: source_id).order(:id)
  end

  # Whether this event describes the shared message itself (its arrival, an edit, a revoke, a
  # reaction), which every member sees the same, rather than something about this device.
  def relay_lookup? = true

  # The admission of the group the event is about, without creating anything: an event about
  # a group this inbox never recorded is about a group nothing was filed for.
  def group_admission
    chat = payload.try(:chat)
    return unless chat.respond_to?(:group?) && chat.group?

    group_contact_inbox = inbox.contact_inboxes.find_by(source_id: chat.id)
    return if group_contact_inbox.nil?

    Whatsapp::Groups::Admission.new(inbox: inbox, group_contact_inbox: group_contact_inbox)
  end
end

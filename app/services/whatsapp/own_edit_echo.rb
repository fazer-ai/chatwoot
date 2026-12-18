# An agent's edit is stored as the editor's markdown and leaves as WhatsApp formatting
# (Channel::Whatsapp#edit_message). A provider that echoes the edits it was asked to make hands
# that rendering back, and applying it would overwrite the stored markdown with its own rendering
# and announce the edit a second time.
#
# The send writes down the exact text it handed the provider, and an inbound edit is our echo only
# when its text is one of those: a match on the current body alone would also swallow an edit made
# on the phone that happens to render the same, and would miss the echo of an earlier dashboard edit
# that a later one has already replaced. Each echo consumes its own entry, so two quick edits whose
# echoes arrive late, in either order, both leave the stored markdown alone.
module Whatsapp::OwnEditEcho
  KEY = 'pending_edit_echoes'.freeze
  # Only edits whose echo has not arrived yet are kept, and a provider that never echoes would
  # otherwise grow the list with every edit.
  LIMIT = 10

  module_function

  # On a row of its own: the caller's instance still has to announce the edit it just wrote, which
  # it reads from that instance's last save.
  def record(message, text)
    row = Message.find(message.id)
    row.with_lock do
      pending = (Array(row.content_attributes[KEY]) + [text]).last(LIMIT)
      row.update!(content_attributes: row.content_attributes.merge(KEY => pending))
    end
  end

  # The provider refused the edit, so no echo of it is coming.
  def forget(message, text)
    row = Message.find(message.id)
    row.with_lock do
      pending = Array(row.content_attributes[KEY])
      index = pending.index(text)
      next if index.nil?

      pending.delete_at(index)
      row.update!(content_attributes: row.content_attributes.merge(KEY => pending))
    end
  end

  # Called by an inbound edit handler under the message's row lock. True when the edit is the echo
  # of one of our sends: its entry is consumed and the provider's clock advances, so an older echo
  # arriving afterwards is still refused as stale, while the stored body and its previous content stay
  # as the agent wrote them.
  def consume(message, content, edited_at)
    pending = Array(message.content_attributes[KEY])
    index = pending.index(content)
    return false if index.nil?

    pending.delete_at(index)
    attributes = message.content_attributes.merge(KEY => pending)
    attributes['edited_at'] = [edited_at, message.edited_at].compact.max if edited_at.present?
    message.update!(content_attributes: attributes)
    true
  end
end

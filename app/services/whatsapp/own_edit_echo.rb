# An agent's edit is stored as the editor's markdown and leaves as WhatsApp formatting
# (Channel::Whatsapp#edit_message). A provider that echoes the edits it was asked to make hands
# that rendering back, and applying it would overwrite the stored markdown with its own
# rendering and announce the edit a second time. Both edit paths (the session layer and Baileys)
# skip an edit that is exactly the WhatsApp rendering of what is stored: it changes nothing the
# contact or the dashboard sees.
#
# Stateless on purpose. It holds for a redelivered echo and for a group message shared by several
# inboxes, and writes nothing. Its known limit: two agent edits saved before either echo arrives,
# where the echo of the first is applied as a new edit. Recorded on fazer-ai/chatwoot#1176.
module Whatsapp::OwnEditEcho
  module_function

  def match?(message, content)
    # Not `is_edited`: that flag is per row, and a group message shared by several inboxes was
    # edited through one of them while the echo reaches every one, as an incoming row where another
    # of the account's numbers wrote it.
    return false unless message.outgoing? || message.account_echo?

    content == Messages::MarkdownRendererService.new(message.content, 'Channel::Whatsapp').render
  end
end

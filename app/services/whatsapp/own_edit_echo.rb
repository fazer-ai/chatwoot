# An agent's edit is stored as the editor's markdown and leaves as WhatsApp formatting
# (Channel::Whatsapp#edit_message). A provider that echoes the edits it was asked to make hands
# that rendering back, and applying it would overwrite the stored markdown with its own
# rendering and announce the edit a second time. Both edit paths (the session layer and Baileys)
# skip an edit that is exactly this echo.
module Whatsapp::OwnEditEcho
  module_function

  def match?(message, content)
    return false unless message.outgoing? && message.is_edited

    content == Messages::MarkdownRendererService.new(message.content, 'Channel::Whatsapp').render
  end
end

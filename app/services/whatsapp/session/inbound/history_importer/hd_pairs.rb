# The two copies of a photo or video sent in HD, in an imported history (Whatsapp::Session::Inbound::HdPair).
module Whatsapp::Session::Inbound::HistoryImporter::HdPairs
  private

  # Asked again, message by message: the other copy of a photo sent in HD may be in this same slice.
  def write_once(conversation, contact, message)
    write(conversation, contact, message) unless hd_pair(message, contact).join
  end

  def hd_pair(message, contact, sender: nil)
    inbound::HdPair.new(inbox: inbox, message: message, contact: contact, sender: sender, history: true)
  end

  # A stored HD copy says again where its standard copy goes, which is forgotten after a while.
  def expect_standard_copies(stored)
    stored.each { |message| hd_pair(message, nil).expect_standard_copy }
  end
end

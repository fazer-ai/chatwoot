# How a group message is filed in the group's conversation in the account's system inbox
# (Whatsapp::Groups::Admission): the inbox that delivered it, which is where its file is fetched
# and who acknowledges it, its direction as the account sees it, and, for one the account's
# numbers wrote, that number's inbox (`sent_via`, Admission#account_author).
Whatsapp::Groups::Relay = Data.define(:delivered_by, :incoming, :sent_via) do
  def initialize(delivered_by:, incoming:, sent_via: nil)
    super
  end
end

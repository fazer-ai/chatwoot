# How a group message is filed in the group's conversation in the account's system inbox
# (Whatsapp::Groups::Admission): the inbox that delivered it, which is where its file is fetched
# and who acknowledges it, its direction as the account sees it, and, for one the account's
# numbers wrote, that number's inbox (`sent_via`, Admission#account_author).
#
# In a replica (Whatsapp::Groups::Replicas) the inbox that delivered it is the replica's own, and
# `replica_stamp` carries, for a message another of the account's numbers wrote, the inbox of that
# number (Admission#replica_author_stamp), empty otherwise.
Whatsapp::Groups::Relay = Data.define(:delivered_by, :incoming, :sent_via, :replica_stamp) do
  def initialize(delivered_by:, incoming:, sent_via: nil, replica_stamp: nil)
    super
  end

  def replica? = !replica_stamp.nil?
end

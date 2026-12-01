# How a group message delivered by another member inbox is filed in the owner's conversation
# (Whatsapp::Groups::Admission): the inbox that delivered it, which is where its file is
# fetched, and its direction as the owner sees it.
Whatsapp::Groups::Relay = Data.define(:delivered_by, :incoming)

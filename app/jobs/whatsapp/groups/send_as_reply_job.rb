# SendReplyJob under the name the releases that sent a group's messages from the system inbox (#1050)
# queued a group reply with. Since #1138 nothing queues it, and it stays so that a job queued by one
# of those releases before the deploy still runs, as a plain SendReplyJob.
class Whatsapp::Groups::SendAsReplyJob < SendReplyJob
end

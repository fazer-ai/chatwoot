# Why a WhatsApp group contact's conversation in a real inbox is closed, and the group's own
# conversation to open instead when the requester may see it (Whatsapp::Groups::ReplyNotice). Asked
# by the dashboard for the conversation it has open, so the link is resolved once per viewer and
# never per row of a list. `null` for every other conversation.
class Api::V1::Accounts::Conversations::GroupReplyNoticesController < Api::V1::Accounts::Conversations::BaseController
  def show
    render json: Whatsapp::Groups::ReplyNotice.new(@conversation).to_h(pundit_user)
  end
end

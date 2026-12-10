# The same WhatsApp group's replicas in the account's other inboxes that the requester may open
# (Whatsapp::Groups::Replicas, #1128), for the "Also in" links of the conversation the dashboard has
# open. Empty for any conversation that is not a group replica.
class Api::V1::Accounts::Conversations::GroupReplicasController < Api::V1::Accounts::Conversations::BaseController
  def show
    replicas = Whatsapp::Groups::Replicas.siblings(@conversation, pundit_user).map do |sibling|
      { id: sibling.display_id, inbox_id: sibling.inbox_id, inbox_name: sibling.inbox.name }
    end
    render json: { replicas: replicas }
  end
end

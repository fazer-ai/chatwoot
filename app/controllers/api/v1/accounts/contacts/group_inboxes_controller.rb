# The account's inboxes that are in a WhatsApp group, and whether the group is on in each, for the
# conversation's send-as picker (Whatsapp::Groups::SendAs). Turning a group on or off is done
# from each inbox's Groups tab.
class Api::V1::Accounts::Contacts::GroupInboxesController < Api::V1::Accounts::Contacts::BaseController
  before_action :ensure_group
  before_action -> { authorize @contact, :show? }

  # Only the inboxes the caller can see: which numbers of the account are in a group is not for
  # an agent who has no access to them.
  def index
    visible = Current.user ? Current.user.assigned_inboxes : Current.account.inboxes
    @memberships = @contact.contact_inboxes.where(inbox_id: visible.select(:id)).includes(inbox: :channel).order(:id)
  end

  private

  def ensure_group
    raise ActiveRecord::RecordNotFound unless @contact.group_type_group?
  end
end

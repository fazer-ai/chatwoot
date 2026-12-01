# The account's inboxes that are in a WhatsApp group, with each one's role in it, for the
# group panel of a conversation. Making one the owner moves the group's conversation there;
# hiding the group resolves it and files nothing until an owner is picked again
# (Whatsapp::Groups::Admission). Changes are for administrators.
class Api::V1::Accounts::Contacts::GroupInboxesController < Api::V1::Accounts::Contacts::BaseController
  before_action :ensure_group
  before_action -> { authorize @contact, :show? }, only: :index
  before_action -> { authorize Current.account, :update? }, only: [:update, :hide]

  rescue_from Whatsapp::Groups::OwnerChange::NotAMember do
    render json: { error: 'not_a_member' }, status: :unprocessable_entity
  end

  # Only the inboxes the caller can see: which numbers of the account are in a group, and
  # which of them owns it, is not for an agent who has no access to them.
  def index
    visible = Current.user ? Current.user.assigned_inboxes : Current.account.inboxes
    @memberships = @contact.contact_inboxes.where(inbox_id: visible.select(:id)).includes(inbox: :channel).order(:id)
  end

  def update
    membership = @contact.contact_inboxes.find_by!(inbox_id: params[:id])
    Whatsapp::Groups::OwnerChange.new(contact_inbox: membership).perform
    head :ok
  end

  def hide
    Whatsapp::Groups::Hide.new(group_contact: @contact).perform
    head :ok
  end

  private

  def ensure_group
    raise ActiveRecord::RecordNotFound unless @contact.group_type_group?
  end
end

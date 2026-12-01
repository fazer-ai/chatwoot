# The account's inboxes that are in a WhatsApp group, with each one's role in it, for the
# group panel of a conversation. Making one the owner moves the group's conversation there;
# hiding the group resolves it and files nothing until an owner is picked again
# (Whatsapp::Groups::Admission). Changes are for administrators.
class Api::V1::Accounts::Contacts::GroupInboxesController < Api::V1::Accounts::Contacts::BaseController
  before_action :ensure_group
  before_action -> { authorize @contact, :show? }, only: :index
  before_action -> { authorize Current.account, :update? }, only: [:update, :hide]

  def index
    @memberships = @contact.contact_inboxes.includes(:inbox).order(:id)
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

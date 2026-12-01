# The account's inboxes that are in a WhatsApp group, with each one's role in it, for the
# group panel of a conversation. Making one the owner files the group there; hiding the group
# resolves it and files nothing until an owner is picked again (Whatsapp::Groups::Admission).
# A reply inbox can also send in the group from the owner's conversation
# (Whatsapp::Groups::SendAs). Changes are for administrators.
class Api::V1::Accounts::Contacts::GroupInboxesController < Api::V1::Accounts::Contacts::BaseController
  before_action :ensure_group
  before_action -> { authorize @contact, :show? }, only: :index
  before_action -> { authorize Current.account, :update? }, only: [:update, :hide]

  rescue_from Whatsapp::Groups::OwnerChange::NotAMember do
    render json: { error: 'not_a_member' }, status: :unprocessable_entity
  end

  rescue_from Whatsapp::Groups::ReplyRole::NotAllowed do
    render json: { error: 'reply_not_allowed' }, status: :unprocessable_entity
  end

  # Only the inboxes the caller can see: which numbers of the account are in a group, and
  # which of them owns it, is not for an agent who has no access to them.
  def index
    visible = Current.user ? Current.user.assigned_inboxes : Current.account.inboxes
    @memberships = @contact.contact_inboxes.where(inbox_id: visible.select(:id)).includes(:inbox).order(:id)
  end

  # `owner` when no role is given, the only change this took before reply inboxes. Hiding the
  # owner is hiding the group, which is `hide`.
  def update
    membership = @contact.contact_inboxes.find_by!(inbox_id: params[:id])
    case params.key?(:role) ? params[:role].to_s : 'owner'
    when 'owner' then Whatsapp::Groups::OwnerChange.new(contact_inbox: membership).perform
    when 'reply' then Whatsapp::Groups::ReplyRole.new(contact_inbox: membership).enable!
    when 'hidden'
      return render json: { error: 'owner_hides_the_group' }, status: :unprocessable_entity if membership.group_owner?

      Whatsapp::Groups::ReplyRole.new(contact_inbox: membership).disable!
    else
      return render json: { error: 'invalid_role' }, status: :unprocessable_entity
    end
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

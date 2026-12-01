# The WhatsApp groups an inbox's number is in, and what the inbox does with each: hidden, or
# the group's owner, where its conversation lives (Whatsapp::Groups::Admission). Listing is
# open to whoever can see the inbox; changing a role is for administrators.
class Api::V1::Accounts::Inboxes::WhatsappGroupsController < Api::V1::Accounts::BaseController
  LIMIT = 500
  ROLES = %w[owner hidden].freeze

  before_action :fetch_inbox
  before_action -> { authorize @inbox, :show? }, only: :index
  before_action -> { authorize @inbox, :update? }, only: :update

  def index
    @memberships = @inbox.contact_inboxes.joins(:contact).merge(Contact.group_type_group).includes(:contact)
                         .order(ContactInbox.arel_table[:group_last_activity_at].desc.nulls_last).limit(LIMIT)
    @owners = ContactInbox.group_owner.where(contact_id: @memberships.map(&:contact_id)).includes(:inbox).index_by(&:contact_id)
  end

  def update
    role = params.require(:role)
    return render json: { error: 'invalid_role' }, status: :unprocessable_entity unless role.in?(ROLES)

    membership = @inbox.contact_inboxes.joins(:contact).merge(Contact.group_type_group).find_by!(contact_id: params[:id])
    apply(role, membership)
    head :ok
  end

  private

  def apply(role, membership)
    return Whatsapp::Groups::OwnerChange.new(contact_inbox: membership).perform if role == 'owner'

    Whatsapp::Groups::Hide.new(group_contact: membership.contact).perform if membership.group_owner?
  end

  def fetch_inbox
    @inbox = Current.account.inboxes.find(params[:inbox_id])
  end
end

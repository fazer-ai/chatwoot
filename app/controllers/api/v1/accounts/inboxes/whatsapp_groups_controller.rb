# The WhatsApp groups an inbox's number is in, and what the inbox does with each: hidden, the
# group's owner, where its conversation lives (Whatsapp::Groups::Admission), or reply, a number
# agents can also send in it as (Whatsapp::Groups::SendAs). Listing is open to whoever can see
# the inbox, a page at a time; changing a role is for administrators.
class Api::V1::Accounts::Inboxes::WhatsappGroupsController < Api::V1::Accounts::BaseController
  PER_PAGE = 100
  # `reply_off` takes the reply role away and nothing else; a server without reply inboxes does
  # not know it and refuses it, where `hidden` on a row that became the owner hides the group.
  ROLES = %w[owner reply hidden reply_off].freeze

  before_action :fetch_inbox
  before_action -> { authorize @inbox, :show? }, only: :index
  before_action -> { authorize @inbox, :update? }, only: :update

  rescue_from Whatsapp::Groups::OwnerChange::NotAMember do
    render json: { error: 'not_a_member' }, status: :unprocessable_entity
  end

  rescue_from Whatsapp::Groups::ReplyRole::NotAllowed do
    render json: { error: 'reply_not_allowed' }, status: :unprocessable_entity
  end

  def index
    @page = [params[:page].to_i, 1].max
    rows = group_rows.offset((@page - 1) * PER_PAGE).limit(PER_PAGE + 1).to_a
    @has_more = rows.size > PER_PAGE
    @memberships = rows.first(PER_PAGE)
    @owners = filing_owners(@memberships.map(&:contact_id))
    @visible_inboxes = visible_inboxes(@owners.values.map(&:inbox_id))
    @can_reply = Whatsapp::Groups::SendAs.sends_as?(@inbox)
  end

  def update
    role = params.require(:role)
    return render json: { error: 'invalid_role' }, status: :unprocessable_entity unless role.in?(ROLES)

    membership = @inbox.contact_inboxes.joins(:contact).merge(Contact.group_type_group).find_by!(contact_id: params[:id])
    apply(role, membership)
    head :ok
  end

  private

  # Most recently active first, with the row id breaking ties so pages never overlap.
  def group_rows
    @inbox.contact_inboxes.joins(:contact).merge(Contact.group_type_group)
          .includes(contact: { avatar_attachment: :blob })
          .order(ContactInbox.arel_table[:group_last_activity_at].desc.nulls_last, id: :desc)
  end

  # The owner each group is actually filed in: one whose number left the group, or of a
  # blocked group, files nothing (Admission#filed?), so the group reads as hidden.
  # The same rule Whatsapp::Groups::Admission files by, an owner whose provider stopped
  # handling groups included.
  def filing_owners(contact_ids)
    ContactInbox.group_owner.where(contact_id: contact_ids, group_left_at: nil)
                .joins(:contact).where(contacts: { blocked: false }).includes(inbox: :channel)
                .select { |row| Whatsapp::Groups::Admission.handles_groups?(row.inbox) }.index_by(&:contact_id)
  end

  # The owners the caller may see by name. Another inbox the caller has no access to is only
  # said to exist, not named.
  def visible_inboxes(inbox_ids)
    scope = Current.user ? Current.user.assigned_inboxes : Current.account.inboxes
    scope.where(id: inbox_ids).index_by(&:id)
  end

  def apply(role, membership)
    case role
    when 'owner' then Whatsapp::Groups::OwnerChange.new(contact_inbox: membership).perform
    when 'reply' then Whatsapp::Groups::ReplyRole.new(contact_inbox: membership).enable!
    when 'reply_off' then Whatsapp::Groups::ReplyRole.new(contact_inbox: membership).disable!
    else hide_here(membership)
    end
  end

  # Hiding the owner hides the group; hiding a reply inbox only stops it from sending there.
  def hide_here(membership)
    return Whatsapp::Groups::Hide.new(group_contact: membership.contact, expected_owner: membership).perform if membership.group_owner?

    Whatsapp::Groups::ReplyRole.new(contact_inbox: membership).disable!
  end

  def fetch_inbox
    @inbox = Current.account.inboxes.find(params[:inbox_id])
  end
end

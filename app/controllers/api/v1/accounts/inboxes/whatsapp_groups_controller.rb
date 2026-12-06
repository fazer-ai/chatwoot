# The WhatsApp groups an inbox's number is in, and whether each is on here: a group that is on in
# an inbox is seen by that inbox's agents (GroupAudience), and each inbox turns it on or off on
# its own. Listing is open to whoever can see the inbox, a page at a time; turning a group on or
# off is for administrators.
class Api::V1::Accounts::Inboxes::WhatsappGroupsController < Api::V1::Accounts::BaseController
  PER_PAGE = 100

  before_action :fetch_inbox
  before_action -> { authorize @inbox, :show? }, only: :index
  before_action -> { authorize @inbox, :update? }, only: [:update, :disable_everywhere]

  rescue_from Whatsapp::Groups::Enable::NotAMember do
    render json: { error: 'not_a_member' }, status: :unprocessable_entity
  end

  def index
    @page = [params[:page].to_i, 1].max
    rows = group_rows.offset((@page - 1) * PER_PAGE).limit(PER_PAGE + 1).to_a
    @has_more = rows.size > PER_PAGE
    @memberships = rows.first(PER_PAGE)
    @elsewhere = enabled_elsewhere(@memberships)
  end

  # `shown: true` turns the group on in this inbox, `shown: false` turns it off here, and the
  # other inboxes are left as they are. Only a JSON boolean: strong params would cast "1" or
  # "yes" into one.
  def update
    shown = params[:shown]
    return render json: { error: 'invalid_shown' }, status: :unprocessable_entity unless [true, false].include?(shown)

    membership = group_membership
    shown ? Whatsapp::Groups::Enable.new(contact_inbox: membership).perform : Whatsapp::Groups::Disable.new(contact_inbox: membership).perform
    head :ok
  end

  # Turns the group off in every inbox it is on in, this one included.
  def disable_everywhere
    Whatsapp::Groups::Disable.everywhere(group_membership.contact)
    head :ok
  end

  private

  def group_membership
    @inbox.contact_inboxes.joins(:contact).merge(Contact.group_type_group).find_by!(contact_id: params[:id])
  end

  # Most recently active first, with the row id breaking ties so pages never overlap.
  def group_rows
    @inbox.contact_inboxes.joins(:contact).merge(Contact.group_type_group)
          .includes(contact: { avatar_attachment: :blob })
          .order(ContactInbox.arel_table[:group_last_activity_at].desc.nulls_last, id: :desc)
  end

  # The other inboxes each group is on in, by group contact. Only those the caller can see are
  # named, the others are only counted.
  def enabled_elsewhere(memberships)
    rows = ContactInbox.group_enabled.where(contact_id: memberships.map(&:contact_id)).where.not(inbox_id: @inbox.id)
    scope = Current.user ? Current.user.assigned_inboxes : Current.account.inboxes
    visible = scope.where(id: rows.select(:inbox_id)).includes(:channel).index_by(&:id)
    rows.order(:id).pluck(:contact_id, :inbox_id).group_by(&:first).transform_values do |pairs|
      { count: pairs.size, inboxes: pairs.filter_map { |_, inbox_id| visible[inbox_id] } }
    end
  end

  def fetch_inbox
    @inbox = Current.account.inboxes.find(params[:inbox_id])
  end
end

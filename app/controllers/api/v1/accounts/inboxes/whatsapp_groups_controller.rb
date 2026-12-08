# The WhatsApp groups an inbox's number is in, and whether each is on here: a group that is on in
# an inbox is seen by that inbox's agents (GroupAudience), and each inbox turns it on or off on
# its own. Listing is open to whoever can see the inbox, a page at a time; turning a group on or
# off is for administrators. A group the number left is not listed: it cannot be turned on here,
# and it is listed again when the number rejoins.
class Api::V1::Accounts::Inboxes::WhatsappGroupsController < Api::V1::Accounts::BaseController
  PER_PAGE = 100

  # Activity is only recorded when a message arrives, so most groups have none for a while: then
  # the most recently created group on WhatsApp first, then, for a group whose creation the
  # provider did not report, the one this inbox saw most recently, then the name. The row id
  # breaks what is left so pages never overlap. Nothing here depends on whether the group is on,
  # so turning one on or off never moves it.
  ORDER = [
    ContactInbox.arel_table[:group_last_activity_at].desc.nulls_last,
    Arel.sql("(CASE WHEN jsonb_typeof(contacts.additional_attributes -> 'group_created_at') = 'number' " \
             "THEN (contacts.additional_attributes ->> 'group_created_at')::numeric END) DESC NULLS LAST"),
    ContactInbox.arel_table[:created_at].desc,
    Arel.sql('LOWER(contacts.name) ASC NULLS LAST'),
    ContactInbox.arel_table[:id].desc
  ].freeze

  before_action :fetch_inbox
  before_action -> { authorize @inbox, :show? }, only: [:index, :show]
  before_action -> { authorize @inbox, :update? }, only: [:update, :disable_everywhere]

  rescue_from Whatsapp::Groups::Enable::NotAMember do
    render json: { error: 'not_a_member' }, status: :unprocessable_entity
  end

  # `q` finds groups by name, and `shown=true` keeps only those on here. `offset` says how many rows
  # the caller already holds, and wins over `page`: the tab drops a group turned off under the shown
  # filter, so the list shrinks under it and a fixed page would skip a group.
  def index
    @page = [params[:page].to_i, 1].max
    offset = params[:offset].present? ? [params[:offset].to_i, 0].max : (@page - 1) * PER_PAGE
    rows = filtered(group_rows).offset(offset).limit(PER_PAGE + 1).to_a
    @has_more = rows.size > PER_PAGE
    @memberships = rows.first(PER_PAGE)
    @elsewhere = enabled_elsewhere(@memberships)
  end

  # One row as the list shows it, which the tab reads again after the modal of the other inboxes.
  def show
    render_row(group_membership)
  end

  # `shown: true` turns the group on in this inbox, `shown: false` turns it off here, and the
  # other inboxes are left as they are. Only a JSON boolean: strong params would cast "1" or
  # "yes" into one.
  def update
    shown = params[:shown]
    return render json: { error: 'invalid_shown' }, status: :unprocessable_entity unless [true, false].include?(shown)

    membership = group_membership
    shown ? Whatsapp::Groups::Enable.new(contact_inbox: membership).perform : Whatsapp::Groups::Disable.new(contact_inbox: membership).perform
    # The row as it is now, so the tab updates it in place instead of reading the list again.
    render_row(membership.reload)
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

  def render_row(membership)
    @membership = membership
    @elsewhere = enabled_elsewhere([membership])
    render :show
  end

  def group_rows
    @inbox.contact_inboxes.joins(:contact).merge(Contact.group_type_group).group_not_left
          .includes(contact: { avatar_attachment: :blob })
          .order(*ORDER)
  end

  def filtered(rows)
    rows = rows.group_enabled if params[:shown].to_s == 'true'
    query = params[:q].to_s.strip
    return rows if query.empty?

    rows.where('contacts.name ILIKE ?', "%#{ContactInbox.sanitize_sql_like(query)}%")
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

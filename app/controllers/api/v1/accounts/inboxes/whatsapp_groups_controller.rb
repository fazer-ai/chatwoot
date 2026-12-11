# The WhatsApp groups an inbox's number is in, and whether each is on here: a group that is on in
# an inbox is seen by that inbox's agents in its replica there (Whatsapp::Groups::Replicas), and each inbox turns it on or off on
# its own. Listing is open to whoever can see the inbox, in numbered pages of 25 with the totals of
# the search; turning a group on or off, one or many at once, is for administrators. A group the
# number left is not listed: it cannot be turned on here, and it is listed again when the number
# rejoins.
class Api::V1::Accounts::Inboxes::WhatsappGroupsController < Api::V1::Accounts::BaseController
  PER_PAGE = 25
  # The most groups a bulk action takes by id: the ones checked by hand on a page.
  MAX_BULK_IDS = 100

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
  before_action -> { authorize @inbox, :update? }, only: [:update, :disable_everywhere, :bulk, :bulk_status]

  rescue_from Whatsapp::Groups::Enable::NotAMember do
    render json: { error: 'not_a_member' }, status: :unprocessable_entity
  end

  # `q` finds groups by name among all of the inbox's, and `shown=true` keeps only those on here.
  # `page` is the numbered page. The totals are those of the search: `total` with every group,
  # `shown_total` with only those on here, which the tab shows on its two filters.
  def index
    @page = [params[:page].to_i, 1].max
    searched = searched(group_base)
    @total = searched.count
    @shown_total = searched.group_enabled.count
    @memberships = shown_only(searched(group_rows)).offset((@page - 1) * PER_PAGE).limit(PER_PAGE).to_a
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

  # Turns on (`shown: true`) or off, in the background (Whatsapp::Groups::Bulk), either the groups
  # checked by hand (`contact_ids`) or every group of a search (`all: true` with `q` and, for the
  # groups on here only, `filter: 'shown'`), which is read when the action starts, not when it was
  # selected. With `dry_run`, only answers how many groups it would change, for the confirmation.
  # An inbox runs one bulk action at a time: another is refused (409) while one runs. Parameters
  # are checked as JSON types, since a string or a list would otherwise be read as some other scope.
  def bulk
    return render json: { error: 'invalid_params' }, status: :unprocessable_entity unless valid_bulk_params?

    rows = bulk_rows
    return render json: { count: Whatsapp::Groups::Bulk.preview(rows, shown: params[:shown]).unscope(:order).count } if params[:dry_run]

    operation = Whatsapp::Groups::Bulk.start(inbox: @inbox, rows: rows, shown: params[:shown])
    return render json: { error: 'already_running' }, status: :conflict if operation.nil?

    render json: { payload: operation }, status: operation['status'] == 'failed' ? :service_unavailable : :accepted
  end

  # The inbox's current bulk action, running or finished, or null.
  def bulk_status
    render json: { payload: Whatsapp::Groups::Bulk.current(@inbox) }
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

  # The groups the number is still in, without order, for counting.
  def group_base
    @inbox.contact_inboxes.joins(:contact).merge(Contact.group_type_group).group_not_left
  end

  def group_rows
    group_base.includes(contact: { avatar_attachment: :blob }).order(*ORDER)
  end

  def bulk_rows
    rows = group_base.order(*ORDER)
    return rows.where(contact_id: params[:contact_ids]) if params[:contact_ids]

    rows = rows.group_enabled if params[:filter] == 'shown'
    searched(rows)
  end

  # Either the ids checked by hand or a whole search, never both.
  def valid_bulk_params?
    [true, false].include?(params[:shown]) && [nil, true, false].include?(params[:dry_run]) &&
      (params[:contact_ids].nil? ? valid_bulk_search? : valid_bulk_ids?)
  end

  def valid_bulk_search?
    params[:all] == true && (params[:q].nil? || params[:q].is_a?(String)) && [nil, '', 'shown'].include?(params[:filter])
  end

  def valid_bulk_ids?
    ids = params[:contact_ids]
    params[:all].nil? && params[:q].nil? && params[:filter].nil? &&
      ids.is_a?(Array) && ids.size.between?(1, MAX_BULK_IDS) && ids.all?(Integer)
  end

  def shown_only(rows)
    params[:shown].to_s == 'true' ? rows.group_enabled : rows
  end

  def searched(rows)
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

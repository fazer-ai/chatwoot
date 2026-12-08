# The WhatsApp groups an inbox's number is in, and whether each is on here: a group that is on in
# an inbox is seen by that inbox's agents (GroupAudience), and each inbox turns it on or off on
# its own. Listing is open to whoever can see the inbox, a page at a time; turning a group on or
# off is for administrators. A group the number left is not listed: it cannot be turned on here,
# and it is listed again when the number rejoins.
class Api::V1::Accounts::Inboxes::WhatsappGroupsController < Api::V1::Accounts::BaseController
  PER_PAGE = 100
  # The tab's filter, for a bulk action: all, the groups on here, or those off.
  BULK_FILTERS = { nil => nil, '' => nil, 'shown' => 'true', 'hidden' => 'false' }.freeze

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

  # `q` finds groups by name, `shown=true` keeps only those on here and `shown=false` those off.
  # `offset` says how many rows the caller already holds, and wins over `page`: the tab drops a group
  # switched out of its filter, so the list shrinks under it and a fixed page would skip a group.
  def index
    rows = filtered(group_rows, query: params[:q].to_s, shown: params[:shown].to_s.presence)
           .offset(list_offset).limit(PER_PAGE + 1).to_a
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

  # Turns on (`shown: true`) or off every group the tab lists under the search `q` and the filter
  # (`filter`: `shown` or `hidden`), in the background (Whatsapp::Groups::Bulk). With `dry_run`, only
  # answers the groups it would change, which the tab shows for confirmation and sends back as
  # `contact_ids`, so a group that would change and was not shown is left alone. An inbox runs one
  # bulk action at a time: another is refused (409) while one runs. Parameters are checked as JSON
  # types, since a string or a list would otherwise be read as some other scope.
  def bulk
    return render json: { error: 'invalid_params' }, status: :unprocessable_entity unless valid_bulk_params?

    rows = filtered(group_scope, query: params[:q].to_s, shown: BULK_FILTERS[params[:filter]])
    return render_bulk_preview(rows) if params[:dry_run]

    operation = Whatsapp::Groups::Bulk.start(inbox: @inbox, rows: rows, shown: params[:shown], confirmed: params[:contact_ids])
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

  def list_offset
    @page = [params[:page].to_i, 1].max
    params[:offset].present? ? [params[:offset].to_i, 0].max : (@page - 1) * PER_PAGE
  end

  def group_rows
    group_scope.includes(contact: { avatar_attachment: :blob })
  end

  def group_scope
    @inbox.contact_inboxes.joins(:contact).merge(Contact.group_type_group).group_not_left.order(*ORDER)
  end

  def valid_bulk_params?
    [true, false].include?(params[:shown]) && BULK_FILTERS.key?(params[:filter]) &&
      (params[:q].nil? || params[:q].is_a?(String)) && [nil, true, false].include?(params[:dry_run]) &&
      valid_contact_ids?
  end

  def valid_contact_ids?
    ids = params[:contact_ids]
    ids.nil? || (ids.is_a?(Array) && ids.all?(Integer))
  end

  def render_bulk_preview(rows)
    ids = Whatsapp::Groups::Bulk.preview(rows, shown: params[:shown]).pluck(:contact_id)
    render json: { count: ids.size, contact_ids: ids }
  end

  # `shown` is `'true'`, `'false'` or nil for all.
  def filtered(rows, query:, shown:)
    rows = rows.where(group_enabled: shown == 'true') if %w[true false].include?(shown)
    query = query.strip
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

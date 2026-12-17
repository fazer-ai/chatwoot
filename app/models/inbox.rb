# frozen_string_literal: true

# == Schema Information
#
# Table name: inboxes
#
#  id                                   :integer          not null, primary key
#  allow_messages_after_resolved        :boolean          default(TRUE)
#  auto_assignment_config               :jsonb
#  business_name                        :string
#  channel_type                         :string
#  csat_config                          :jsonb            not null
#  csat_survey_enabled                  :boolean          default(FALSE)
#  drop_assignee_outside_team_on_reopen :boolean          default(FALSE), not null
#  email_address                        :string
#  enable_auto_assignment               :boolean          default(TRUE)
#  enable_email_collect                 :boolean          default(TRUE)
#  greeting_enabled                     :boolean          default(FALSE)
#  greeting_message                     :string
#  lock_to_single_conversation          :boolean          default(FALSE), not null
#  name                                 :string           not null
#  out_of_office_message                :string
#  prevent_assignment_takeover          :boolean          default(FALSE), not null
#  reopen_owner                         :integer          default(0), not null
#  reopen_owner_window_hours            :integer
#  restrict_assignment_to_working_hours :boolean          default(FALSE), not null
#  sender_name_type                     :integer          default("friendly"), not null
#  timezone                             :string           default("UTC")
#  whatsapp_groups_auto_show_since      :datetime
#  whatsapp_groups_system               :boolean          default(FALSE), not null
#  working_hours_enabled                :boolean          default(FALSE)
#  created_at                           :datetime         not null
#  updated_at                           :datetime         not null
#  account_id                           :integer          not null
#  channel_id                           :integer          not null
#  portal_id                            :bigint
#
# Indexes
#
#  index_inboxes_on_account_id                   (account_id)
#  index_inboxes_on_channel_id_and_channel_type  (channel_id,channel_type)
#  index_inboxes_on_portal_id                    (portal_id)
#
# Foreign Keys
#
#  fk_rails_...  (portal_id => portals.id)
#

class Inbox < ApplicationRecord
  include Reportable
  include Avatarable
  include OutOfOffisable
  include AccountCacheRevalidator
  include InboxAgentAvailability
  include InboxBrandedEmailLayoutable
  include InboxBotStatus
  include InboxReopenOwner
  include InboxCsat
  include InboxPortalPasswordProtection

  # Not allowing characters:
  # The WhatsApp groups system inbox has no name: it is never shown, and the column identifies it (#1100).
  validates :name, presence: true, unless: :whatsapp_groups_system?
  validates :account_id, presence: true
  validates :timezone, inclusion: { in: TZInfo::Timezone.all_identifiers }
  validates :out_of_office_message, length: { maximum: Limits::OUT_OF_OFFICE_MESSAGE_MAX_LENGTH }
  validates :greeting_message, length: { maximum: Limits::GREETING_MESSAGE_MAX_LENGTH }
  validate :ensure_valid_max_assignment_limit
  validate -> { errors.add(:portal_id, :invalid) if portal_id.present? && portal&.account_id != account_id }, if: :will_save_change_to_portal_id?

  belongs_to :account
  belongs_to :portal, optional: true

  belongs_to :channel, polymorphic: true, dependent: :destroy

  has_many :campaigns, dependent: :destroy_async
  has_many :contact_inboxes, dependent: :destroy_async
  has_many :contact_identity_signing_keys, class_name: 'ContactIdentity::SigningKey', dependent: :destroy_async
  has_many :contacts, through: :contact_inboxes

  has_many :inbox_members, dependent: :destroy_async
  has_many :inbox_signatures, dependent: :destroy_async
  has_many :members, through: :inbox_members, source: :user
  has_many :conversations, dependent: :destroy_async
  has_many :messages, dependent: :destroy_async
  has_many :scheduled_messages, dependent: :destroy_async
  has_many :recurring_scheduled_messages, dependent: :destroy_async
  has_many :email_templates, dependent: :destroy_async

  has_one :inbox_assignment_policy, dependent: :destroy
  has_one :assignment_policy, through: :inbox_assignment_policy

  # Round-robin inboxes that hold assignment while closed but have no assignment policy,
  # which the periodic job would otherwise skip, leaving what arrived while closed unassigned.
  scope :holding_assignment_without_policy, lambda {
    where(restrict_assignment_to_working_hours: true, enable_auto_assignment: true).where.missing(:inbox_assignment_policy)
  }
  has_one :agent_bot_inbox, dependent: :destroy_async
  has_one :agent_bot, through: :agent_bot_inbox
  has_many :agent_bot_observers, dependent: :destroy_async
  has_many :observer_agent_bots, through: :agent_bot_observers, source: :agent_bot
  has_many :webhooks, dependent: :destroy_async
  has_many :hooks, dependent: :destroy_async, class_name: 'Integrations::Hook'

  enum :sender_name_type, { friendly: 0, professional: 1 }

  KEPT_SYSTEM_INBOX_ERROR = 'This is the internal inbox that keeps the account\'s WhatsApp group conversations; ' \
                            'it is deleted only with the account'

  before_destroy :capture_filtered_unread_count_user_ids, prepend: true
  before_destroy :keep_whatsapp_groups_system_inbox, prepend: true
  after_destroy :delete_round_robin_agents

  after_create_commit :dispatch_create_event
  after_update_commit :dispatch_update_event
  after_destroy_commit :invalidate_filtered_unread_counts_after_destroy

  scope :order_by_name, -> { order('lower(name) ASC') }

  # Adds multiple members to the inbox
  # @param user_ids [Array<Integer>] Array of user IDs to add as members
  # @return [void]
  def add_members(user_ids)
    created_members = inbox_members.create!(user_ids.map { |user_id| { user_id: user_id } })
    update_account_cache if created_members.any?
  end

  # Removes multiple members from the inbox
  # @param user_ids [Array<Integer>] Array of user IDs to remove
  # @return [void]
  def remove_members(user_ids)
    removed_members = inbox_members.where(user_id: user_ids).destroy_all
    update_account_cache if removed_members.any?
  end

  # Sanitizes inbox name for balanced email provider compatibility
  # ALLOWS: /'._- and Unicode letters/numbers/emojis
  # REMOVES: Forbidden chars (\<>@"()) + spam-trigger symbols (!#$%&*+=?^`{|}~)
  def sanitized_name
    return default_name_for_blank_name if name.blank?

    sanitized = apply_sanitization_rules(name)
    sanitized.blank? && email? ? display_name_from_email : sanitized
  end

  # The WhatsApp groups system inbox holds every group conversation of its account, so it goes only with the account
  # (#1100): the async destroy of Account#whatsapp_groups_inbox runs once the account row is gone.
  def kept_whatsapp_groups_system_inbox?
    whatsapp_groups_system? && Account.exists?(account_id)
  end

  # The system inbox is read as its account, whatever its row says (#1100): it is never shown as an inbox, a process
  # from before the upgrade can still create it under the old name after the migration ran, and Enterprise exports
  # and alerts print this straight from the model, where the account is what the issue names a group after.
  def name
    whatsapp_groups_system? ? account.name : super
  end

  def sanitized_business_name
    # The hidden WhatsApp groups inbox (#1091) is never named to a customer: its mail goes out under the account.
    return sanitize_raw_name(account.name) || account.name if whatsapp_groups_system?

    sanitize_raw_name(business_name) || sanitized_name
  end

  def sms?
    channel_type == 'Channel::Sms'
  end

  def facebook?
    channel_type == 'Channel::FacebookPage'
  end

  def instagram?
    (facebook? || instagram_direct?) && channel.instagram_id.present?
  end

  def instagram_direct?
    channel_type == 'Channel::Instagram'
  end

  def tiktok?
    channel_type == 'Channel::Tiktok'
  end

  def web_widget?
    channel_type == 'Channel::WebWidget'
  end

  # The hidden inbox that keeps an account's WhatsApp group conversations is built on the API
  # channel, and is none of the things an API inbox is: no client posts to it and it has no webhook.
  def api?
    channel_type == 'Channel::Api' && !whatsapp_groups_system?
  end

  def email?
    channel_type == 'Channel::Email'
  end

  def twilio?
    channel_type == 'Channel::TwilioSms'
  end

  def twitter?
    channel_type == 'Channel::TwitterProfile'
  end

  def telegram?
    channel_type == 'Channel::Telegram'
  end

  def whatsapp?
    channel_type == 'Channel::Whatsapp'
  end

  def twilio_whatsapp?
    channel_type == 'Channel::TwilioSms' && channel.medium == 'whatsapp'
  end

  def assignable_agents
    (account.users.where(id: members.select(:user_id)) + account.administrators).uniq
  end

  # Whether one user is among #assignable_agents (the inbox's members and the account's administrators), without
  # loading either list.
  def assignable_agent?(user)
    members.exists?(user.id) || account.administrators.exists?(user.id)
  end

  def inbox_type
    channel.name
  end

  def webhook_data
    {
      id: id,
      name: name,
      updated_at: updated_at&.floor(6).to_f
    }
  end

  def callback_webhook_url
    host = ENV.fetch('FRONTEND_URL', nil)
    case channel_type
    when 'Channel::TwilioSms'
      "#{host}/twilio/callback"
    when 'Channel::Sms'
      "#{host}/webhooks/sms/#{channel.phone_number.delete_prefix('+')}"
    when 'Channel::Line'
      "#{host}/webhooks/line/#{channel.line_channel_id}"
    when 'Channel::Whatsapp'
      host = ENV.fetch('INTERNAL_HOST_URL', nil) if channel.use_internal_host?
      "#{host}/webhooks/whatsapp/#{channel.phone_number}"
    end
  end

  def member_ids_with_assignment_capacity
    members.ids
  end

  def auto_assignment_v2_enabled?
    account.feature_enabled?('assignment_v2')
  end

  # Closed by the weekly schedule, with the inbox set to hold assignment until it opens.
  # `out_of_office?` is already false whenever business hours are off.
  def assignment_closed?
    restrict_assignment_to_working_hours? && out_of_office?
  end

  # Callers (Reauthorizable) only invoke this on a real transition, so the previous
  # value is always the inverse of the new boolean value.
  # Whether a WhatsApp group this inbox lists for the first time is shown here on its own, at the
  # group's first message (Whatsapp::Groups::Admission). Stored as the moment it was turned on:
  # only a group listed from then on is new, so turning it on never shows the groups already
  # listed, and turning it off and on again starts counting again. Saving it on while it is on
  # keeps the moment.
  def whatsapp_groups_auto_show
    whatsapp_groups_auto_show_since.present?
  end

  def whatsapp_groups_auto_show=(value)
    if value
      self.whatsapp_groups_auto_show_since ||= Time.current
    else
      self.whatsapp_groups_auto_show_since = nil
    end
  end

  def dispatch_reauthorization_event(reauthorization_required)
    return if ENV['ENABLE_INBOX_EVENTS'].blank?

    changed_attributes = { reauthorization_required: [!reauthorization_required, reauthorization_required] }
    Rails.configuration.dispatcher.dispatch(INBOX_UPDATED, Time.zone.now, inbox: self, changed_attributes: changed_attributes)
  end

  private

  def keep_whatsapp_groups_system_inbox
    return unless kept_whatsapp_groups_system_inbox?

    errors.add(:base, KEPT_SYSTEM_INBOX_ERROR)
    throw :abort
  end

  def default_name_for_blank_name
    email? ? display_name_from_email : ''
  end

  def sanitize_raw_name(raw)
    return nil if raw.blank?

    result = apply_sanitization_rules(raw)
    result.presence
  end

  def apply_sanitization_rules(name)
    name.gsub(/[\\<>@"!#$%&*+=?^`{|}~:;()]/, '')        # Remove forbidden chars
        .gsub(/[\x00-\x1F\x7F]/, ' ')                   # Replace control chars with spaces
        .gsub(/\A[[:punct:]]+|[[:punct:]]+\z/, '')      # Remove leading/trailing punctuation
        .gsub(/\s+/, ' ')                               # Normalize spaces
        .strip
  end

  def display_name_from_email
    channel.email.split('@').first.parameterize.titleize
  end

  def dispatch_create_event
    return if ENV['ENABLE_INBOX_EVENTS'].blank?

    Rails.configuration.dispatcher.dispatch(INBOX_CREATED, Time.zone.now, inbox: self)
  end

  def dispatch_update_event
    return if ENV['ENABLE_INBOX_EVENTS'].blank?

    Rails.configuration.dispatcher.dispatch(INBOX_UPDATED, Time.zone.now, inbox: self, changed_attributes: previous_changes)
  end

  def ensure_valid_max_assignment_limit
    # overridden in enterprise/app/models/enterprise/inbox.rb
  end

  def delete_round_robin_agents
    ::AutoAssignment::InboxRoundRobinService.new(inbox: self).clear_queue
  end

  def capture_filtered_unread_count_user_ids
    return if account.blank?

    @filtered_unread_count_user_ids = (inbox_members.pluck(:user_id) + account.account_users.administrator.pluck(:user_id)).uniq
  end

  def invalidate_filtered_unread_counts_after_destroy
    invalidator = ::Conversations::UnreadCounts::FilteredCountInvalidator.new(account)
    invalidator.conversation_changed!
    invalidator.users_visibility_changed!(user_ids: @filtered_unread_count_user_ids)
  end

  def check_channel_type?
    ['Channel::Email', 'Channel::Api', 'Channel::WebWidget'].include?(channel_type)
  end
end

Inbox.prepend_mod_with('Inbox')
Inbox.include_mod_with('Audit::Inbox')
Inbox.include_mod_with('Concerns::Inbox')

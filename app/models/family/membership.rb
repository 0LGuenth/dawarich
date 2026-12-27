# frozen_string_literal: true

class Family::Membership < ApplicationRecord
  self.table_name = 'family_memberships'

  belongs_to :family
  belongs_to :user

  validates :user_id, presence: true
  validates :user_id, uniqueness: { scope: :family_id, message: 'is already a member of this family' }
  validates :role, presence: true

  # Enforce both caps at the model level so direct creates
  # (e.g. console) can't bypass the service-only checks.
  validate :within_user_family_limit, on: :create
  validate :within_family_member_limit, on: :create

  enum :role, { owner: 0, member: 1 }

  FAMILY_MAP_LAYER = 'Family Members'
  VALID_HISTORY_WINDOWS = %w[24h 7d 30d all].freeze

  after_create :clear_family_cache
  after_create :enable_family_map_layer
  after_update :clear_family_cache
  after_destroy :clear_family_cache
  after_destroy :cleanup_on_departure

  def sharing_active?
    return false unless user&.feature_enabled?(:family)

    sharing_stored?
  end

  def sharing_stored?
    return false unless sharing_enabled?

    sharing_expires_at.blank? || sharing_expires_at.future?
  end

  def update_sharing!(enabled, duration: nil, share_history: nil, history_window: nil)
    if enabled
      self.sharing_enabled = true
      self.sharing_started_at ||= Time.current
      self.share_history = share_history unless share_history.nil?
      self.history_window = validate_history_window(history_window) if history_window.present?

      if duration.present?
        apply_duration(duration)
      elsif sharing_duration.present?
        self.sharing_expires_at = carried_sharing_expiry
      end
    else
      self.sharing_enabled = false
      self.sharing_expires_at = nil
      self.sharing_started_at = nil
    end

    save!
  end

  def sharing_duration_label
    sharing_duration.presence || 'permanent'
  end

  def latest_location
    return nil unless sharing_active?

    visible_points = Maps::PrivacyZoneMasker.new(user).mask_points(user.scoped_points.complete.not_anomaly)
    latest_point = visible_points.select(:lonlat, :timestamp).order(timestamp: :desc).first
    return nil unless latest_point

    {
      user_id: user.id,
      email: user.email,
      name: user.display_name,
      latitude: latest_point.lat,
      longitude: latest_point.lon,
      timestamp: latest_point.timestamp,
      updated_at: Time.zone.at(latest_point.timestamp)
    }
  end

  def history_points(start_at:, end_at:)
    return Point.none unless sharing_active?
    return Point.none unless share_history?
    return Point.none unless sharing_started_at || history_before_sharing?

    window_start = case history_window
                   when '24h' then 24.hours.ago
                   when '30d' then 30.days.ago
                   when 'all' then 1.year.ago
                   else 7.days.ago
                   end

    effective_start = [start_at, window_start]
    effective_start << sharing_started_at unless history_before_sharing?
    effective_start = effective_start.max
    return Point.none if effective_start >= end_at

    user.scoped_points
        .complete
        .not_anomaly
        .where('timestamp >= ? AND timestamp <= ?', effective_start.to_i, end_at.to_i)
        .order(timestamp: :asc)
  end

  def history_before_sharing?
    user&.family_history_before_sharing? || false
  end

  def sharing_started_at
    setting_started_at = user&.settings&.dig('family', 'location_sharing', 'started_at')
    if setting_started_at.present?
      begin
        return Time.zone.parse(setting_started_at)
      rescue ArgumentError
        nil
      end
    end
    super
  end

  private

  # MAX_FAMILIES applies to all instances including self-hosted
  def within_user_family_limit
    return if user.nil? || user.family_memberships.count < UserFamily::MAX_FAMILIES

    errors.add(:base, "You have reached the maximum number of families (#{UserFamily::MAX_FAMILIES})")
  end

  # MAX_MEMBERS bypasses self-hosted (mirrors Family#full?, counting members not pending invites).
  def within_family_member_limit
    return if DawarichSettings.self_hosted? || family.nil?
    return if family.family_memberships.count < Family::MAX_MEMBERS

    errors.add(:base, 'This family has reached the maximum number of members.')
  end

  def apply_duration(duration)
    self.sharing_duration = duration
    self.sharing_expires_at = expiry_for(duration)
  end

  def expiry_for(duration)
    case duration
    when '1h' then 1.hour.from_now
    when '6h' then 6.hours.from_now
    when '12h' then 12.hours.from_now
    when '24h' then 24.hours.from_now
    when 'permanent' then nil
    else duration.to_i.positive? ? duration.to_i.hours.from_now : nil
    end
  end

  # Re-enabling without an explicit duration keeps a still-active expiry,
  # but an already-lapsed one is re-armed from the preserved duration.
  def carried_sharing_expiry
    return nil if sharing_expires_at.blank?
    return sharing_expires_at if sharing_expires_at.future?

    expiry_for(sharing_duration)
  end

  def validate_history_window(window)
    VALID_HISTORY_WINDOWS.include?(window) ? window : UserFamily::DEFAULT_HISTORY_WINDOW
  end

  def clear_family_cache
    family.clear_member_cache!
  end

  # A new member should see the family on the map without hunting for the toggle.
  def enable_family_map_layer
    settings = user.settings || {}
    layers = Array(settings['enabled_map_layers'] || Users::SafeSettings::DEFAULT_VALUES['enabled_map_layers'])
    return if layers.include?(FAMILY_MAP_LAYER)

    user.update_columns(settings: settings.merge('enabled_map_layers' => layers + [FAMILY_MAP_LAYER]))
  end

  # Without a family the layer has nothing to show and the map would report a failed load.
  def disable_family_map_layer
    settings = user.settings || {}
    layers = Array(settings['enabled_map_layers'])
    return unless layers.include?(FAMILY_MAP_LAYER)

    user.update_columns(settings: settings.merge('enabled_map_layers' => layers - [FAMILY_MAP_LAYER]))
  end

  def cleanup_on_departure
    revoke_inherited_subscription

    # Disable user-level location sharing when leaving their last family
    if !user.in_family? && user.settings_hash.dig('family', 'location_sharing', 'enabled') == true
      current_settings = user.settings_hash.deep_dup
      current_settings['family']['location_sharing'] = { 'enabled' => false }
      user.update!(settings: current_settings)
    end
    disable_family_map_layer unless user.in_family?

    # Expire pending location requests for this family involving the departing user
    Family::LocationRequest
      .pending
      .where(family_id: family_id)
      .where('requester_id = ? OR target_user_id = ?', user_id, user_id)
      .update_all(status: Family::LocationRequest.statuses[:expired], updated_at: Time.current)
  rescue StandardError => e
    ExceptionReporter.call(e, "Error cleaning up on family departure: #{e.message}")
  end

  def revoke_inherited_subscription
    return if DawarichSettings.self_hosted?
    return if owner?
    return unless user.sub_source_none?
    return if other_active_family_access?

    user.update!(plan: :lite, status: :inactive, active_until: Time.current)
  end

  def other_active_family_access?
    user.families.where.not(id: family_id).any?(&:access_live?)
  end
end

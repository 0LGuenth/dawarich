# frozen_string_literal: true

class Api::FamilySerializer
  def initialize(user, base_url:)
    @user = user
    @base_url = base_url
  end

  # Keeps the upstream single-family shape; members and requests from all of
  # the user's families are intermixed and tagged with their family.
  def call
    {
      lapsed: false,
      history_before_sharing_supported: true,
      family: { name: active_family&.name },
      me: me_payload,
      members: members_payload,
      location_requests: {
        incoming: user.received_location_requests.active
                      .includes(:requester, :family)
                      .map { |request| incoming_request(request) },
        outgoing: user.sent_location_requests.active
                      .includes(:family)
                      .map { |request| outgoing_request(request) }
      },
      seats: seats_payload,
      can_invite: managed_family&.can_add_members? || false
    }.merge(owner_payload)
  end

  private

  attr_reader :user, :base_url

  def active_family
    @active_family ||= user.family_memberships.order(created_at: :desc).first&.family
  end

  def active_membership
    @active_membership ||= user.membership_for(active_family) if active_family
  end

  def me_payload
    {
      user_id: user.id,
      owner: active_membership&.owner? || false,
      sharing: {
        enabled: active_membership&.sharing_active? || false,
        duration: active_membership&.sharing_duration_label || user.family_sharing_duration,
        expires_at: active_membership&.sharing_expires_at&.iso8601,
        started_at: active_membership&.sharing_started_at&.iso8601,
        share_history: active_membership&.share_history? || false,
        history_window: active_membership&.history_window || user.family_history_window,
        history_before_sharing: user.family_history_before_sharing?
      },
      inherits_plan: inherits_plan?
    }
  end

  # The condition under which Family::Membership#revoke_inherited_subscription
  # downgrades the account when its holder leaves.
  def inherits_plan?
    !DawarichSettings.self_hosted? && !user.family_owner? && user.sub_source_none?
  end

  def managed_family
    @managed_family ||= user.managed_family
  end

  # Seats of the family new invitations go to.
  def seats_payload
    seat_family = managed_family || active_family
    {
      limit: DawarichSettings.self_hosted? ? nil : Family::MAX_MEMBERS,
      members: seat_family.member_count,
      pending: seat_family.pending_invitations_count
    }
  end

  # Invitation links let anyone holding them join, so only the owner gets them.
  def owner_payload
    return {} unless user.family_owner?

    invitations = user.owned_families.flat_map do |family|
      Api::FamilyInvitationSerializer.pending_for(family, base_url:)
    end
    { invitations: invitations }
  end

  def members_payload
    members = user.family_memberships.includes(:family).order(created_at: :desc).flat_map do |membership|
      membership.family.members.includes(:family_memberships).map do |member|
        member_membership = member.membership_for(membership.family)
        sharing_active = member_membership&.sharing_active? || false
        history_shared = sharing_active && (member_membership&.share_history? || false)
        {
          user_id: member.id,
          email: member.email,
          name: member.display_name,
          email_initial: prefixed_initial(membership.family, member),
          family_id: membership.family.id,
          family_name: membership.family.name,
          owner: member.owner_of?(membership.family),
          sharing_enabled: sharing_active,
          share_history: history_shared,
          history_window: history_shared ? member_membership.history_window : nil,
          history_before_sharing: member.family_history_before_sharing?,
          sharing_started_at: member_membership&.sharing_started_at&.iso8601,
          joined_at: member_membership&.created_at&.iso8601
        }
      end
    end

    dedupe_members(members)
  end

  # Deduplicate by user_id to present one consolidated member list.
  def dedupe_members(members)
    members
      .group_by { |m| m[:user_id] }
      .map do |_id, entries|
        entries.max_by { |e| [e[:sharing_enabled] ? 1 : 0, e[:family_id] == active_family&.id ? 1 : 0] }
      end
  end

  # Avatar initial carries the family when the user is in several families.
  def prefixed_initial(family, member)
    initial = member.initial
    return initial unless multi_family? && family&.name.present?

    "#{family.name.first}#{initial}".upcase
  end

  def multi_family?
    @multi_family ||= user.family_memberships.count > 1
  end

  def incoming_request(request)
    {
      id: request.id,
      requester: { user_id: request.requester_id, email: request.requester.email },
      suggested_duration: request.suggested_duration,
      expires_at: request.expires_at.iso8601,
      created_at: request.created_at.iso8601,
      family_id: request.family_id,
      family_name: request.family.name
    }
  end

  def outgoing_request(request)
    {
      id: request.id,
      target_user_id: request.target_user_id,
      created_at: request.created_at.iso8601,
      family_id: request.family_id,
      family_name: request.family.name
    }
  end
end

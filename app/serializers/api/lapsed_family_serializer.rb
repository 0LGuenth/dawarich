# frozen_string_literal: true

# A user whose Membership survives but whose Entitlement has gone. The payload
# carries only what is needed to explain the state — the family's name and
# whether this user is the Family owner, so the client can offer renewal to the
# one person who can act on it. Member identities and locations are deliberately
# absent: a lapsed user has no entitlement to them. The owner is the exception:
# they get the other members' emails and the pending invitations, as on the web
# lapsed page, so they can remove members, revoke invitations and dissolve the
# family without renewing first.
class Api::LapsedFamilySerializer
  def initialize(user, base_url:)
    @user = user
    @base_url = base_url
  end

  def call
    {
      lapsed: true,
      family: { name: active_family&.name },
      me: {
        user_id: user.id,
        owner: active_membership&.owner? || false
      }
    }.merge(owner_payload)
  end

  private

  attr_reader :user, :base_url

  def active_family
    @active_family ||= user.family_memberships.order(created_at: :desc).first&.family
  end

  def active_membership
    @active_membership ||= user.membership_for(active_family)
  end

  def owner_payload
    return {} unless user.family_owner?

    {
      members: other_members.map do |member|
        { user_id: member.id, email: member.email, email_initial: member.email.first.upcase,
          owner: member.family_memberships.owner.exists?(family_id: owned_family_ids) }
      end,
      invitations: user.owned_families.flat_map do |family|
        Api::FamilyInvitationSerializer.pending_for(family, base_url:)
      end
    }
  end

  def owned_family_ids
    @owned_family_ids ||= user.owned_families.pluck(:id)
  end

  # Members of all owned families, merged into one list.
  def other_members
    User.joins(:family_memberships).where(family_memberships: { family_id: owned_family_ids })
        .where.not(id: user.id).distinct.order(:id)
  end
end

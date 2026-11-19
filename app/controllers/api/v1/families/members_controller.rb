# frozen_string_literal: true

class Api::V1::Families::MembersController < Api::V1::Families::BaseController
  include Api::FamilyErrorRendering

  # Leaving and removing stay open after the family plan lapses, as on the web.
  skip_before_action :ensure_family_feature_available!

  # Deleting your own id leaves the active family; the owner deleting another id
  # removes that member from all shared owned families.
  def destroy
    target = User.find_by(id: params[:user_id])
    return render_family_error(:member_not_found) unless target

    families = target == current_api_user ? [active_family] : target_families_for_removal(target)
    return render_family_error(:member_not_found) if families.empty?

    families.each do |family|
      service = Families::Memberships::Destroy.new(user: current_api_user, family: family, member_to_remove: target)
      return render_family_service_error(service) unless service.call
    end

    head :no_content
  end

  private

  def target_families_for_removal(target)
    shared = current_api_user.families.where(id: target.families.select(:id)).to_a
    return [] if shared.empty?

    owned = shared.select { |family| current_api_user.owner_of?(family) }
    owned.presence || [shared.first]
  end
end

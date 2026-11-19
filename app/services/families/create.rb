# frozen_string_literal: true

module Families
  class Create
    include ActiveModel::Validations

    attr_reader :user, :name, :family, :error_message, :error_code

    validates :name, presence: {
      message: ->(*) { I18n.t('services.families.create.family_name_is_required') }
    }
    validates :name, length: {
      maximum: 50,
      message: ->(*) { I18n.t('services.families.create.family_name_must_be_50_characters_or_less') }
    }

    def initialize(user:, name:)
      @user = user
      @name = name&.strip
      @error_message = nil
    end

    def call
      unless valid?
        @error_code = :invalid_name
        return false
      end
      return false unless validate_user_eligibility
      return false unless validate_feature_access

      ActiveRecord::Base.transaction do
        create_family
        create_owner_membership
      end

      true
    rescue ActiveRecord::RecordInvalid => e
      handle_record_invalid_error(e)

      false
    rescue StandardError => e
      handle_generic_error(e)

      false
    end

    private

    def validate_user_eligibility
      return true if user.can_create_more_families?

      @error_code = :family_limit_reached
      @error_message = "You have reached the maximum number of families (#{UserFamily::MAX_FAMILIES})"
      false
    end

    def validate_feature_access
      return true if user.entitlements.can_create_family?

      # Only reachable on cloud — self-hosted short-circuits in can_create_family?
      @error_code = :family_plan_required
      @error_message = I18n.t('services.families.create.family_feature_requires_an_active_subscription')

      false
    end

    def create_family
      @family = Family.create!(name: name, creator: user)
    end

    # Lock the user row so concurrent creates can't both pass the MAX_FAMILIES check
    def create_owner_membership
      user.with_lock do
        Family::Membership.create!(family: family, user: user, role: :owner)
      end
    end

    def handle_record_invalid_error(error)
      @error_code = :unexpected_error
      @error_message =
        if family&.errors&.any?
          family.errors.full_messages.first
        else
          I18n.t('services.families.create.failed_to_create_family', message: error.message)
        end
    end

    def handle_generic_error(error)
      @error_code = :unexpected_error
      ExceptionReporter.call(error, "Unexpected error in Families::Create: #{error.message}")
      @error_message = I18n.t(
        'services.families.create.an_unexpected_error_occurred_while_creating_the_family_please_try'
      )
    end
  end
end

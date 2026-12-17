# frozen_string_literal: true

module ActionMailerPacer
  # Checks shared by the configuration and +pace_deliveries+.
  module Settings # :nodoc:
    ON_LIMIT = %i[auto raise send].freeze
    MODES = %i[spaced counted].freeze
    PRIORITIES = %i[normal high].freeze

    module_function

    def one_of(setting, value, allowed)
      return value if allowed.include?(value)

      raise ConfigurationError, "#{setting} must be one of #{allowed.map(&:inspect).join(", ")}, not #{value.inspect}"
    end

    def seconds(setting, value)
      return value.to_f if number?(value) && value >= 0

      raise ConfigurationError, "#{setting} must be a number of seconds, 0 or more, not #{value.inspect}"
    end

    def callable(setting, value)
      return value if value.nil? || value.respond_to?(:call)

      raise ConfigurationError, "#{setting} must be a lambda that takes an error, not #{value.inspect}"
    end

    def number?(value)
      value.is_a?(ActiveSupport::Duration) || (value.is_a?(Numeric) && value.real? && value.to_f.finite?)
    end
  end
end

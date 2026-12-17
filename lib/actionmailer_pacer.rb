# frozen_string_literal: true

require "active_support"
require "active_support/lazy_load_hooks"
require "active_support/isolated_execution_state"
require "active_support/error_reporter"
require "active_support/notifications"

require_relative "actionmailer_pacer/version"
require_relative "actionmailer_pacer/errors"
require_relative "actionmailer_pacer/settings"
require_relative "actionmailer_pacer/limit"
require_relative "actionmailer_pacer/booking"
require_relative "actionmailer_pacer/usage"
require_relative "actionmailer_pacer/configuration"
require_relative "actionmailer_pacer/pacing"
require_relative "actionmailer_pacer/job_run"
require_relative "actionmailer_pacer/pacer"
require_relative "actionmailer_pacer/mailer"
require_relative "actionmailer_pacer/railtie" if defined?(Rails::Railtie)

module ActionMailerPacer
  @config = Configuration.new
  @pacings = {}

  class << self
    attr_reader :config

    def configure
      yield config
      config
    end

    # Treats the block as one background job. Active Job and Sidekiq jobs are
    # recognized without this; use it for other job systems.
    def in_job(&block)
      JobRun.track(&block)
    end

    # Returns a Usage for each limit of this name. A mailer that uses the name
    # must be loaded, which is always so when the app loads all code at start.
    def usage(name)
      pacing = @pacings[name.to_s] ||
               raise(ConfigurationError, "no mailer that is loaded uses pace_deliveries #{name.inspect}")
      limits = pacing.limits

      limits.zip(config.store.used(pacing.name, limits)).map do |limit, used|
        Usage.new(mode: limit.mode, count: limit.count, per: limit.period, reserve: limit.reserve, used: used)
      end
    end

    def register(pacing) # :nodoc:
      @pacings[pacing.name] = pacing
    end

    def instrument(event, payload, &block) # :nodoc:
      ActiveSupport::Notifications.instrument("#{event}.actionmailer_pacer", payload, &block)
    end

    def reset! # :nodoc:
      @config = Configuration.new
    end
  end
end

ActiveSupport.on_load(:action_mailer) { include ActionMailerPacer::Mailer }
ActiveSupport.on_load(:active_job) { prepend ActionMailerPacer::JobRun::ActiveJob }

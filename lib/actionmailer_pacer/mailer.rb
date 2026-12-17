# frozen_string_literal: true

require "active_support/concern"
require "active_support/core_ext/class/attribute"

module ActionMailerPacer
  # Included in ActionMailer::Base.
  module Mailer
    extend ActiveSupport::Concern

    included do
      class_attribute :_delivery_pacing, instance_accessor: false, instance_predicate: false
      class_attribute :_pacing_priority, instance_accessor: false, instance_predicate: false, default: :normal
      class_attribute :_pacing_expiry, instance_accessor: false, instance_predicate: false
      around_deliver :record_delivery_in_job_run
    end

    class_methods do
      # Keeps this mailer, and those that inherit from it, under a sending limit.
      #
      #   pace_deliveries :ses, limits: [{ count: 12, per: 1.second }, { count: 50_000, per: 1.day }]
      #
      # An email goes when every limit has room. Mailers that use the same name
      # share the limits. Options:
      # [:limits]   the limits, or a lambda that returns them
      # [:count_by] +:recipient+ (default) or +:message+
      # [:max_wait] overrides the configured +max_wait+
      # [:on_limit] overrides the configured +on_limit+
      # [:throttled_by] overrides the configured +throttled_by+
      # [:if]       a method name or lambda; emails are only paced when it is true
      def pace_deliveries(name, limits:, **options)
        if @paces_deliveries
          raise ConfigurationError, "#{self.name || "a mailer"} calls pace_deliveries twice, and only the last call " \
                                    "would count. Put all limits in one list"
        end

        self._delivery_pacing = ActionMailerPacer.register(Pacing.new(name, limits: limits, **options), self)
        @paces_deliveries = true # Not inherited: a subclass may replace the limits.
        # Calling this again in a subclass replaces the callback, not adds to it.
        before_deliver :pace_delivery
      end

      # With +:high+, this mailer and those that inherit from it can also use the
      # +reserve+ of a limit. The default is +:normal+.
      def pace_priority(priority)
        self._pacing_priority = Settings.one_of(:pace_priority, priority, Settings::PRIORITIES)
      end

      # Drops an email from +deliver_later+ that cannot go out within this time, such
      # as a login code that would no longer work. The time starts when the email was
      # meant to go. Also for mailers that inherit from this one; nil turns it off.
      def pace_expiry(time)
        seconds = time && Settings.seconds(:pace_expiry, time)
        raise ConfigurationError, "pace_expiry must be more than 0 seconds" if seconds&.zero?

        self._pacing_expiry = seconds
      end
    end

    private

    def pace_delivery
      @_pacer = Pacer.new(self, self.class._delivery_pacing)
      return unless @_pacer.call == :expired

      @_expired_in_pacer = true
      throw :abort
    end

    # Runs for every mailer, paced or not. A failed attempt counts as sent too,
    # because the provider may have accepted the email before the error.
    def record_delivery_in_job_run
      yield
      attempted = true
    rescue Error # One of ours, raised before the email was handed over.
      raise
    rescue Exception => e # rubocop:disable Lint/RescueException
      attempted = true
      pause = @_pacer&.pause_after(e)
      raise unless pause

      attempted = false # The provider did not accept it.
      raise unless @_pacer.refused(e, pause) == :expired
    ensure
      # When the job is postponed, none of the lines above run.
      JobRun.current&.sent! if attempted && !@_expired_in_pacer && Pacer.delivering?(message)
    end
  end
end

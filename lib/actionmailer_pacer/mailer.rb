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
      # [:if]       a method name or lambda; emails are only paced when it is true
      def pace_deliveries(name, limits:, **options)
        self._delivery_pacing = ActionMailerPacer.register(Pacing.new(name, limits: limits, **options))
        # Calling this again in a subclass replaces the callback, not adds to it.
        before_deliver :pace_delivery
      end

      # With +:high+, this mailer and those that inherit from it can also use the
      # +reserve+ of a limit. The default is +:normal+.
      def pace_priority(priority)
        self._pacing_priority = Settings.one_of(:pace_priority, priority, Settings::PRIORITIES)
      end
    end

    private

    def pace_delivery
      Pacer.new(self, self.class._delivery_pacing).call
    end

    # Runs for every mailer, paced or not. A failed attempt counts as sent too,
    # because the provider may have accepted the email before the error.
    def record_delivery_in_job_run
      yield
      attempted = true
    rescue Error # One of ours, raised before the email was handed over.
      raise
    rescue Exception # rubocop:disable Lint/RescueException
      attempted = true
      raise
    ensure
      # When the job is postponed, none of the lines above run.
      JobRun.current&.sent! if attempted && Pacer.delivering?(message)
    end
  end
end

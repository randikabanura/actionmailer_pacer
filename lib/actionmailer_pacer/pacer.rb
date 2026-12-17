# frozen_string_literal: true

module ActionMailerPacer
  # Books room for one email. Then lets it go, waits, puts the job back in the
  # queue, drops the email or raises.
  class Pacer # :nodoc:
    # Added to a delivery method, to tell its errors from those that the app's own
    # +after_deliver+ raises once the email is out.
    module RememberError
      attr_reader :actionmailer_pacer_error

      def deliver!(...)
        super
      rescue StandardError => e
        @actionmailer_pacer_error = e
        raise
      end
    end

    # False for the placeholder Action Mailer uses when a mailer method never
    # calls +mail+, and when deliveries are turned off.
    def self.delivering?(message)
      !message.is_a?(ActionMailer::Base::NullMail) && message.perform_deliveries
    end

    def initialize(mailer, pacing)
      @mailer = mailer
      @message = mailer.message
      @pacing = pacing
      @priority = mailer.class._pacing_priority
      @run = JobRun.current
    end

    # Returns :expired when the email must not be sent.
    def call
      return unless paced?

      @message.delivery_method.singleton_class.prepend(RememberError) if @pacing.throttled_by
      return book(max_wait: nil) if @run ? @run.send_anyway? : config.outside_jobs == :count

      postponable = @run&.can_postpone?(@mailer.class)
      time_left = remaining_time if postponable
      return expire(nil) if time_left&.negative?
      return refuse(EmailTooLarge.new(@pacing.name, cost, too_small), nil) if too_small

      booking = book(max_wait: [@pacing.max_wait, time_left].compact.min, line: (@priority if postponable),
                     longest_place: time_left)
      if booking.nil?
        nil # The store failed, and the email goes anyway.
      elsif booking.booked?
        wait(booking.wait) if booking.wait.positive?
      elsif time_left && booking.wait > time_left
        expire(booking.wait)
      else
        error = LimitReached.new(@pacing.name, booking.wait)
        postpone(booking, time_left, error: error, send_anyway: send_anyway?) if postponable
        refuse(error, booking.wait)
      end
    end

    # Returns for how many seconds to pause after this error, or nil when it does
    # not mean that the provider wants fewer emails.
    def pause_after(error)
      method = @message.delivery_method
      return unless method.is_a?(RememberError) && error.equal?(method.actionmailer_pacer_error)

      seconds = @pacing.throttled_by.call(error) || return
      return seconds.to_f if Settings.number?(seconds) && !seconds.negative?

      raise ConfigurationError, "throttled_by must return a number of seconds or nil, not #{seconds.inspect}"
    end

    # The provider refused the email. Pauses the limit for all processes and puts
    # the job back in the queue. Returns if it cannot, or :expired when the email
    # must not be sent anymore.
    def refused(error, pause)
      ActionMailerPacer.instrument(:throttled, payload(wait: pause))
      @mailer.logger&.warn("[actionmailer_pacer] The provider refused an email of #{@mailer.class.name}. " \
                           "Pausing #{@pacing.name} for #{pause.round(1)} seconds")
      postponable = @run&.can_postpone?(@mailer.class)
      time_left = remaining_time if postponable
      booking = hold_back(pause, postponable, time_left)
      return unless postponable
      return expire(booking.wait) if time_left && booking.wait > time_left

      postpone(booking, time_left, error: error, refused: true)
    end

    private

    # Pauses the limit, and finds this email's place in line after the pause.
    def hold_back(pause, postponable, time_left)
      config.store.pause(@pacing.name, pause)
      return unless postponable

      config.store.book(@pacing.name, limits, cost: cost, max_wait: 0, line: @priority, longest_place: time_left)
    rescue StandardError => e
      ActionMailerPacer.instrument(:store_error, payload(error: e, sent: false))
      report(e, "Could not pause")
      Booking.new(booked: false, wait: pause, place: pause)
    end

    def config = ActionMailerPacer.config
    def limits = @limits ||= @pacing.limits.map { |limit| limit.for_priority(@priority) }

    # Never put addresses or subjects in here.
    def payload(**more) = { limit: @pacing.name, mailer: @mailer.class.name, priority: @priority, **more }

    def wait(seconds)
      ActionMailerPacer.instrument(:wait, payload(wait: seconds)) { sleep(seconds) }
    end

    def paced?
      self.class.delivering?(@message) &&
        !@message.delivery_method.is_a?(Mail::TestMailer) &&
        @pacing.applies_to?(@mailer)
    end

    # A spaced limit lets any email through and makes the next one wait longer.
    def too_small = limits.find { |limit| limit.counted? && cost > limit.count }

    # The seconds in which this email must go out, or nil if it never expires.
    def remaining_time
      expiry = @mailer.class._pacing_expiry
      expiry - @run.age if expiry && @run.age
    end

    def expire(wait)
      age = @run.age
      ActionMailerPacer.instrument(:expired, payload(age: age, wait: wait, job_id: @run.job_id))
      @mailer.logger&.warn("[actionmailer_pacer] Dropped an email of #{@mailer.class.name} after #{age.round} seconds, " \
                           "it could not go out within #{@mailer.class._pacing_expiry.round}")
      :expired
    end

    def postpone(booking, time_left, **reason)
      place = booking.place || booking.wait
      # A counted limit frees a whole block at once. With no spaced limit to keep
      # the jobs apart, spread them over the next block.
      place += rand * limits.map(&:block_us).max / 1_000_000.0 if limits.all?(&:counted?)
      # The others in line may not all come back, so an email that would be too late
      # still gets its chances. It comes back at a random time, to keep them apart.
      place = booking.wait + (rand * (time_left - booking.wait)) if time_left && place > time_left

      @run.postpone(JobRun::Postponement.new(place: place, payload: payload(wait: booking.wait), **reason))
    end

    def refuse(error, wait)
      ActionMailerPacer.instrument(:limit_reached, payload(wait: wait, sent: send_anyway? ? true : false))
      raise error unless send_anyway?

      book(max_wait: nil)
    end

    def send_anyway?
      case @pacing.on_limit
      when :send then true
      when :raise then false
      else @run&.sent?
      end
    end

    def cost
      return 1 if @pacing.count_by == :message

      [@message.destinations.size, 1].max
    end

    # Returns nil when the store fails and the email should go anyway.
    def book(max_wait:, line: nil, longest_place: nil)
      # A wrong setting is not a store failure, so find it before the rescue.
      store = config.store
      limits = self.limits
      begin
        store.book(@pacing.name, limits, cost: cost, max_wait: max_wait, line: line, longest_place: longest_place)
      rescue StandardError => e
        sent = config.on_store_error == :send
        ActionMailerPacer.instrument(:store_error, payload(error: e, sent: sent))
        raise StoreError, "Could not book the #{@pacing.name} sending limit: #{e.class}" unless sent

        report(e, "Sent without pacing")
        nil
      end
    end

    def report(error, outcome)
      ActiveSupport.error_reporter.report(error, handled: true, severity: :warning,
                                                 context: { limit: @pacing.name }, source: "actionmailer_pacer")
      @mailer.logger&.warn("[actionmailer_pacer] #{outcome}, the store failed: #{error.class}: #{error.message}")
    end
  end
end

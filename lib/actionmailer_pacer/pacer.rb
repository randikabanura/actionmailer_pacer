# frozen_string_literal: true

module ActionMailerPacer
  # Books room for one email. Then lets it go, waits, puts the job back in the
  # queue or raises.
  class Pacer # :nodoc:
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

    def call
      return unless paced?
      return book(max_wait: nil) if @run ? @run.send_anyway? : config.outside_jobs == :count
      return refuse(EmailTooLarge.new(@pacing.name, cost, too_small), nil) if too_small

      postponable = @run&.can_postpone?(@mailer.class)
      booking = book(max_wait: @pacing.max_wait, line: (@priority if postponable))
      if booking.nil?
        nil # The store failed, and the email goes anyway.
      elsif booking.booked?
        wait(booking.wait) if booking.wait.positive?
      else
        error = LimitReached.new(@pacing.name, booking.wait)
        postpone(booking, error) if postponable
        refuse(error, booking.wait)
      end
    end

    private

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

    def postpone(booking, error)
      place = booking.place
      # A counted limit frees a whole block at once. With no spaced limit to keep
      # the jobs apart, spread them over the next block.
      place += rand * limits.map(&:block_us).max / 1_000_000.0 if limits.all?(&:counted?)

      @run.postpone(JobRun::Postponement.new(place: place, error: error, send_anyway: send_anyway?,
                                             payload: payload(wait: booking.wait)))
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
    def book(max_wait:, line: nil)
      # A wrong setting is not a store failure, so find it before the rescue.
      store = config.store
      limits = self.limits
      begin
        store.book(@pacing.name, limits, cost: cost, max_wait: max_wait, line: line)
      rescue StandardError => e
        sent = config.on_store_error == :send
        ActionMailerPacer.instrument(:store_error, payload(error: e, sent: sent))
        raise StoreError, "Could not book the #{@pacing.name} sending limit: #{e.class}" unless sent

        report(e)
        nil
      end
    end

    def report(error)
      ActiveSupport.error_reporter.report(error, handled: true, severity: :warning,
                                                 context: { limit: @pacing.name }, source: "actionmailer_pacer")
      @mailer.logger&.warn("[actionmailer_pacer] Sent without pacing, the store failed: #{error.class}: #{error.message}")
    end
  end
end

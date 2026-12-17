# frozen_string_literal: true

module ActionMailerPacer
  # One run of a background job. Remembers whether an email has gone out, because
  # running the job again would then send it twice.
  class JobRun # :nodoc:
    KEY = :actionmailer_pacer_job_run

    # Why and when a job should come back. +refused+ when the provider refused the
    # email, rather than the gem.
    Postponement = Data.define(:place, :error, :send_anyway, :refused, :payload) do
      def initialize(refused: false, send_anyway: false, **) = super
    end

    class << self
      def current = ActiveSupport::IsolatedExecutionState[KEY]

      def track(...)
        outer = current
        run = ActiveSupport::IsolatedExecutionState[KEY] = new(outer, ...)
        yield run
      ensure
        ActiveSupport::IsolatedExecutionState[KEY] = outer
      end
    end

    # With +send_anyway+, emails go even when there is no room.
    def initialize(outer, job: nil, send_anyway: false)
      @outer = outer
      @job = job
      @send_anyway = send_anyway
      @sent = false
    end

    def send_anyway? = @send_anyway
    def sent? = @sent

    # A job can run another one inside itself, and repeating it repeats both.
    def sent!
      @sent = true
      @outer&.sent!
    end

    # Only a job that does nothing but deliver this mailer's email can run again
    # without repeating other work.
    def can_postpone?(mailer_class)
      !@sent && !@send_anyway && (@job.is_a?(ActionMailer::MailDeliveryJob) || @job.is_a?(mailer_class.delivery_job))
    end

    def job_id = @job.job_id

    # The seconds since the job was meant to start for the first time, or nil if it
    # never was in a queue.
    def age
      due_at = @job.actionmailer_pacer_due_at
      [Time.now.to_f - due_at, 0.0].max if due_at
    end

    # Leaves the job at once. Uses throw because no rescue in the mailer or the
    # job can stop it. Returns only if the email is sent from another fiber or
    # thread than the job runs in, which throw cannot leave.
    def postpone(postponement)
      throw self, postponement
    rescue UncaughtThrowError
      nil
    end

    module ActiveJob
      DUE_AT = "actionmailer_pacer_due_at"

      # Active Job's own times start again each time a job goes back in the queue.
      def actionmailer_pacer_due_at # :nodoc:
        @actionmailer_pacer_due_at ||= (scheduled_at || enqueued_at)&.to_f
      end

      def serialize
        @actionmailer_pacer_due_at ? super.merge(DUE_AT => @actionmailer_pacer_due_at) : super
      end

      def deserialize(job_data)
        super
        @actionmailer_pacer_due_at = job_data[DUE_AT]
      end

      def perform_now
        result = postponement = nil
        JobRun.track(job: self) { |run| postponement = catch(run) { result = super(); nil } }
        return result unless postponement

        payload = postponement.payload
        if actionmailer_pacer_requeue(postponement.place)
          ActionMailerPacer.instrument(:reschedule, payload.merge(wait: postponement.place, job_id: job_id))
          return
        end

        unless postponement.refused
          ActionMailerPacer.instrument(:limit_reached, payload.merge(sent: postponement.send_anyway))
        end
        raise postponement.error unless postponement.send_anyway

        JobRun.track(job: self, send_anyway: true) { super() }
      end

      private

      # Runs after the job's own code, so that a transaction around it cannot undo
      # this. Returns false when the job cannot be scheduled.
      def actionmailer_pacer_requeue(wait)
        self.executions -= 1 # This run was not an attempt.
        retry_job(wait: wait)
      rescue NotImplementedError # The inline adapter, for example.
        false
      end
    end

    # For native Sidekiq jobs, which do not go through Active Job.
    class SidekiqMiddleware
      def call(_job, _payload, _queue) = JobRun.track { yield }
    end
  end
end

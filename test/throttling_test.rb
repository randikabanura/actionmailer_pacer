# frozen_string_literal: true

require "test_helper"

class TooFast < StandardError
  def initialize(message = "454 Throttling for one@example.com") = super
end

class ThrottleMailer < ActionMailer::Base
  default from: "from@example.com", to: "one@example.com"
  pace_deliveries :provider, limits: [{ count: 10, per: 1.second }]

  class << self
    attr_accessor :rescued, :after
  end
  rescue_from(TooFast) { |error| self.class.rescued = error }
  after_deliver { self.class.after&.call }

  def hello(headers = {}) = mail(subject: "Secret", body: "Hello", **headers)

  def many(count)
    count.times { |i| self.class.hello(to: "p#{i}@example.com").deliver_now }
  end
end

class UrgentThrottleMailer < ThrottleMailer
  pace_priority :high
end

class ExpiringThrottleMailer < ThrottleMailer
  pace_expiry 1.minute
end

class OwnRuleMailer < ThrottleMailer
  pace_deliveries :other_provider, limits: [{ count: 10, per: 1.second }],
                                   throttled_by: ->(error) { 30 if error.is_a?(IOError) }
end

class ThrottleJob < ActiveJob::Base
  def perform = ThrottleMailer.hello.deliver_now
end

module ThrottlingTests
  def setup
    super
    freeze_time
    ThrottleMailer.rescued = ThrottleMailer.after = nil
    ActionMailerPacer.config.throttled_by = ->(error) { 20.seconds if error.message.include?("Throttling") }
    @events = []
    @log = StringIO.new
    ActionMailer::Base.logger = Logger.new(@log, level: :warn)
    @subscription = ActiveSupport::Notifications.subscribe(/\.actionmailer_pacer\z/) { |event| @events << event }
  end

  def teardown
    ActiveSupport::Notifications.unsubscribe(@subscription)
    ActionMailer::Base.logger = nil
    ThrottleMailer.after = nil
    refute_match(/example\.com|Secret/, @events.map { |event| event.payload.except(:error) }.inspect + @log.string)
    super
  end

  def queued = ActiveJob::Base.queue_adapter.enqueued_jobs
  def run_next = ActiveJob::Base.execute(JSON.parse(queued.shift.select { |key, _| key.is_a?(String) }.to_json))
  def names = @events.map { |event| event.name.delete_suffix(".actionmailer_pacer") }
  def refuse(error = TooFast.new) = MemoryDelivery.before = ->(_) { raise error }
  def accept = MemoryDelivery.before = nil

  def next_wait(name = "provider")
    limits = [ActionMailerPacer::Limit.parse({ count: 10, per: 1 })]
    ActionMailerPacer.config.store.book(name, limits, cost: 1, max_wait: 0).wait
  end

  def advance(seconds)
    travel seconds
    clock.pass seconds
  end

  def test_the_email_goes_back_in_the_queue_and_goes_out_after_the_pause
    refuse
    ThrottleMailer.hello.deliver_later
    run_next
    assert_empty MemoryDelivery.deliveries
    assert_nil ThrottleMailer.rescued
    assert_equal 1, queued.size
    assert_equal 0, queued.first["executions"]
    assert_in_delta Time.now.to_f + 20, queued.first[:at]
    assert_equal %w[throttled reschedule], names
    assert_equal({ limit: "provider", mailer: "ThrottleMailer", priority: :normal, wait: 20.0 }, @events.first.payload)
    assert_match(/Pausing provider for 20.0 seconds/, @log.string)

    accept
    advance 20
    run_next
    assert_equal 1, MemoryDelivery.deliveries.size
    assert_empty queued
  end

  def test_all_other_mail_of_that_name_waits_too
    refuse
    run_job(ThrottleMailer, :hello)
    accept
    run_job(ThrottleMailer, :hello)
    run_job(UrgentThrottleMailer, :hello)
    assert_raises(ActionMailerPacer::LimitReached) { ThrottleJob.perform_now }
    assert_empty MemoryDelivery.deliveries
    # Not all at once. Urgent mail has its own line.
    assert_equal([20, 20.1, 20], queued.map { |job| (job[:at] - Time.now.to_f).round(3) })

    run_job(OwnRuleMailer, :hello) # Another name.
    assert_equal 1, MemoryDelivery.deliveries.size
  end

  def test_nothing_changes_for_other_errors
    refuse IOError.new("full mailbox")
    assert_raises(IOError) { run_job(ThrottleMailer, :hello) }
    assert_empty queued
    assert_empty @events
    assert_operator next_wait, :<=, 0.1
  end

  def test_nothing_changes_without_the_setting
    ActionMailerPacer.config.throttled_by = nil
    refuse
    run_job(ThrottleMailer, :hello)
    assert_kind_of TooFast, ThrottleMailer.rescued
    assert_empty queued
    assert_empty @events
    assert_operator next_wait, :<=, 0.1
  end

  def test_a_mailer_can_have_its_own_rule
    refuse IOError.new
    run_job(OwnRuleMailer, :hello)
    assert_in_delta Time.now.to_f + 30, queued.first[:at]
    queued.clear
    advance 30

    refuse
    run_job(OwnRuleMailer, :hello)
    assert_kind_of TooFast, OwnRuleMailer.rescued
    assert_empty queued
  end

  def test_a_job_with_other_work_gets_the_error_and_the_rest_waits
    refuse
    ThrottleJob.perform_now
    assert_kind_of TooFast, ThrottleMailer.rescued
    assert_empty queued
    assert_in_delta 20, next_wait
  end

  def test_outside_a_job_the_rest_waits_too
    refuse
    ThrottleMailer.hello.deliver_now
    assert_kind_of TooFast, ThrottleMailer.rescued
    assert_in_delta 20, next_wait
  end

  # Running the job again would send the first two again.
  def test_a_job_that_has_already_sent_an_email_is_not_put_back
    MemoryDelivery.before = ->(_) { raise TooFast if MemoryDelivery.deliveries.size == 2 }
    run_job(ThrottleMailer, :many, 3)
    assert_equal 2, MemoryDelivery.deliveries.size
    assert_kind_of TooFast, ThrottleMailer.rescued
    assert_empty queued
  end

  def test_a_refused_email_does_not_count_as_sent
    refuse
    ActionMailerPacer.in_job do |run|
      ThrottleMailer.hello.deliver_now
      refute_predicate run, :sent?
    end
  end

  # The email is out, so it must not be sent again.
  def test_an_error_after_delivery_does_not_count_as_refused
    ThrottleMailer.after = -> { raise TooFast }
    run_job(ThrottleMailer, :hello)
    assert_equal 1, MemoryDelivery.deliveries.size
    assert_kind_of TooFast, ThrottleMailer.rescued
    assert_empty queued
    assert_empty @events
  end

  def test_an_email_that_would_be_too_late_is_dropped
    ActionMailerPacer.config.throttled_by = ->(_) { 2.minutes }
    refuse
    ExpiringThrottleMailer.hello.deliver_later
    run_next
    assert_nil ThrottleMailer.rescued
    assert_empty queued
    assert_equal %w[throttled expired], names
    assert_in_delta 120, @events.last.payload[:wait]
  end

  def test_an_email_can_be_refused_several_times
    refuse
    ThrottleMailer.hello.deliver_later
    3.times do
      run_next
      assert_equal 1, queued.size
      advance 20
    end
    accept
    run_next
    assert_equal 1, MemoryDelivery.deliveries.size
  end

  def test_the_queue_cannot_schedule
    adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :inline
    refuse
    assert_raises(TooFast) { run_job(ThrottleMailer, :hello) }
    assert_equal %w[throttled], names
  ensure
    ActiveJob::Base.queue_adapter = adapter
  end

  def test_the_email_goes_back_in_the_queue_when_the_store_fails
    refuse
    def (ActionMailerPacer.config.store).pause(...) = raise("down")
    run_job(ThrottleMailer, :hello)
    assert_in_delta Time.now.to_f + 20, queued.first[:at]
    assert_equal %w[throttled store_error reschedule], names
    assert_match(/Could not pause, the store failed/, @log.string)
  end

  def test_rejects_a_rule_that_returns_no_time
    [true, -1, "5"].each do |result|
      ActionMailerPacer.config.throttled_by = ->(_) { result }
      refuse IOError.new # Rails would give the mailer its TooFast, the cause.
      error = assert_raises(ActionMailerPacer::ConfigurationError) { run_job(ThrottleMailer, :hello) }
      assert_match(/throttled_by must return/, error.message)
      assert_kind_of IOError, error.cause
    end
  end

  def test_false_means_another_error
    ActionMailerPacer.config.throttled_by = ->(_) { false }
    refuse
    run_job(ThrottleMailer, :hello)
    assert_kind_of TooFast, ThrottleMailer.rescued
  end
end

class RedisThrottlingTest < PacerTest
  include ThrottlingTests

  def setup
    super
    TestStores.use(:redis, clock: clock)
  end
end

class DatabaseThrottlingTest < PacerTest
  include ThrottlingTests

  def setup
    super
    TestStores.use(:database, clock: clock)
  end
end

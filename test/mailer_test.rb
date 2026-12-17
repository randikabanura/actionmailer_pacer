# frozen_string_literal: true

require "test_helper"

class PacedMailer < ActionMailer::Base
  default from: "from@example.com", to: "one@example.com"
  pace_deliveries :ses, limits: [{ count: 10, per: 1.second }], max_wait: 0.35

  def hello(headers = {}) = mail(subject: "Hi", body: "Hello", **headers)
  def nothing = nil

  # Sends several emails itself, then one of its own.
  def many(count)
    count.times { |i| self.class.hello(to: "p#{i}@example.com").deliver_now }
  end
end

class RaisingMailer < PacedMailer
  pace_deliveries :ses, limits: [{ count: 10, per: 1.second }], max_wait: 0.35, on_limit: :raise
end

class SendingMailer < PacedMailer
  pace_deliveries :ses, limits: [{ count: 10, per: 1.second }], max_wait: 0.35, on_limit: :send
end

class CountingMessagesMailer < PacedMailer
  pace_deliveries :ses, limits: [{ count: 10, per: 1.second }], count_by: :message
end

class ConditionalMailer < PacedMailer
  class << self
    attr_accessor :paced
  end
  pace_deliveries :ses, limits: [{ count: 10, per: 1.second }], if: :paced?

  private

  def paced? = self.class.paced
end

class DailyMailer < PacedMailer
  pace_deliveries :daily, limits: [{ count: 200, per: 1.second }, { count: 3, per: 1.day }]
end

class DailySendingMailer < DailyMailer
  pace_deliveries :daily, limits: [{ count: 200, per: 1.second }, { count: 3, per: 1.day }], on_limit: :send
end

class OnlyDailyMailer < PacedMailer
  pace_deliveries :only_daily, limits: [{ count: 2, per: 1.day }]
end

class UnpacedMailer < ActionMailer::Base
  default from: "from@example.com", to: "unpaced@example.com"
  def hello = mail(subject: "Hi", body: "Hello")
end

class UnpacedThenPacedJob < ActiveJob::Base
  def perform
    UnpacedMailer.hello.deliver_now
    PacedMailer.hello.deliver_now
  end
end

class PacedJob < ActiveJob::Base
  def perform(mailer = "PacedMailer", *args) = mailer.constantize.hello(*args).deliver_now
end

class RescuingMailer < PacedMailer
  class << self
    attr_accessor :rescued
  end
  rescue_from(Exception) { self.class.rescued = true }
end

class CustomDeliveryJob < ActiveJob::Base
  retry_on StandardError, attempts: 2
  def perform(mailer, action, delivery, args:) = mailer.constantize.public_send(action, *args).public_send(delivery)
end

class CustomJobMailer < PacedMailer
  self.delivery_job = CustomDeliveryJob
end

class UnwillingJob < ActionMailer::MailDeliveryJob
  before_enqueue { throw :abort }
end

# Runs a delivery job inside itself, then sends an email of its own.
class OuterJob < ActiveJob::Base
  def perform
    ActionMailer::MailDeliveryJob.perform_now("PacedMailer", "hello", "deliver_now", args: [])
    PacedMailer.hello.deliver_now
  end
end

class FiberMailer < PacedMailer
  def many(_) = Enumerator.new { |y| y << self.class.hello.deliver_now }.next
end

module MailerTests
  LIMITS = [ActionMailerPacer::Limit.parse({ count: 10, per: 1 })].freeze

  # Makes the next email wait this many tenths of a second.
  def fill(tenths) = ActionMailerPacer.config.store.book("ses", LIMITS, cost: tenths, max_wait: nil)
  def next_wait = ActionMailerPacer.config.store.book("ses", LIMITS, cost: 1, max_wait: nil).wait

  def test_a_job_waits_for_its_turn
    time = elapsed { 4.times { run_job(PacedMailer, :hello) } }
    assert_equal 4, MemoryDelivery.deliveries.size
    assert_operator time, :>=, 0.29
  end

  def test_counts_to_cc_and_bcc
    run_job(CountingMessagesMailer, :hello, { to: %w[a@x.test b@x.test], cc: "c@x.test", bcc: "d@x.test" })
    assert_in_delta 0.1, next_wait
    setup
    PacedMailer.hello(to: %w[a@x.test b@x.test], cc: "c@x.test", bcc: "d@x.test").deliver_now
    assert_in_delta 0.4, next_wait
  end

  def test_ignores_a_mailer_method_that_sends_nothing
    run_job(PacedMailer, :nothing)
    assert_equal 0, next_wait
  end

  def test_outside_a_job_it_counts_but_never_waits
    fill(20)
    assert_operator elapsed { PacedMailer.hello.deliver_now }, :<, 1 # It would have to wait 2 seconds.
    assert_in_delta 2.1, next_wait
  end

  def test_waiting_outside_a_job_can_be_turned_on
    ActionMailerPacer.config.outside_jobs = :wait
    fill(3)
    assert_operator elapsed { PacedMailer.hello.deliver_now }, :>=, 0.29
    fill(20)
    assert_raises(ActionMailerPacer::LimitReached) { PacedMailer.hello.deliver_now }
  end

  def test_raises_when_the_wait_is_too_long
    fill(20)
    error = assert_raises(ActionMailerPacer::LimitReached) { PacedJob.perform_now }
    assert_equal "ses", error.limit_name
    assert_in_delta 2, error.retry_in
    assert_in_delta Time.now + 2, error.retry_at
    assert_empty MemoryDelivery.deliveries
    refute_match(/example\.com/, error.message)
  end

  def test_on_limit_send_sends_and_counts
    fill(20)
    assert_operator elapsed { PacedJob.perform_now("SendingMailer") }, :<, 1
    assert_equal 1, MemoryDelivery.deliveries.size
    assert_in_delta 2.1, next_wait
  end

  def test_five_people_with_room_for_three_get_one_email_each
    MemoryDelivery.before = ->(_) { fill(20) if MemoryDelivery.deliveries.size == 2 }
    run_job(PacedMailer, :many, 5)
    assert_equal Array.new(5) { |i| "p#{i}@example.com" }, MemoryDelivery.recipients
  end

  def test_on_limit_raise_raises_even_after_an_email_was_sent
    MemoryDelivery.before = ->(_) { fill(20) if MemoryDelivery.deliveries.size == 2 }
    assert_raises(ActionMailerPacer::LimitReached) { run_job(RaisingMailer, :many, 5) }
    assert_equal 3, MemoryDelivery.deliveries.size
  end

  def test_an_unpaced_email_also_counts_as_sent
    fill(20)
    UnpacedThenPacedJob.perform_now
    assert_equal 2, MemoryDelivery.deliveries.size
  end

  def test_a_refused_email_does_not_count_as_sent
    fill(30)
    ActionMailerPacer.in_job do
      2.times { assert_raises(ActionMailerPacer::LimitReached) { PacedMailer.hello.deliver_now } }
    end
  end

  def test_the_sent_record_is_cleared_when_the_job_ends
    PacedJob.perform_now
    fill(20)
    assert_raises(ActionMailerPacer::LimitReached) { PacedJob.perform_now }
  end

  def test_does_nothing_when_deliveries_are_off
    PacedMailer.perform_deliveries = false
    run_job(PacedMailer, :hello)
    assert_equal 0, next_wait
  ensure
    PacedMailer.perform_deliveries = true
  end

  def test_does_nothing_for_the_test_delivery_method
    run_job(PacedMailer, :hello, { delivery_method: :test })
    assert_equal 0, next_wait
  end

  def test_if_condition
    ConditionalMailer.paced = false
    run_job(ConditionalMailer, :hello)
    assert_equal 0, next_wait
    setup
    ConditionalMailer.paced = true
    run_job(ConditionalMailer, :hello)
    assert_operator next_wait, :>, 0
  end

  def test_an_overriding_mailer_counts_once
    SendingMailer.hello.deliver_now
    assert_in_delta 0.1, next_wait
  end

  def test_a_daily_limit_stops_the_job
    3.times { PacedJob.perform_now("DailyMailer") }
    error = assert_raises(ActionMailerPacer::LimitReached) { PacedJob.perform_now("DailyMailer") }
    assert_includes 86_390..86_700, error.retry_in
    assert_equal 3, MemoryDelivery.deliveries.size
  end

  # Rescheduling

  def queued = ActiveJob::Base.queue_adapter.enqueued_jobs

  def assert_rescheduled(wait)
    assert_empty MemoryDelivery.deliveries
    assert_equal 1, queued.size
    assert_in_delta Time.now.to_f + wait, queued.first[:at]
  end

  def test_a_delivery_job_goes_back_in_the_queue
    fill(20)
    run_job(PacedMailer, :hello)
    assert_rescheduled 2
  end

  def test_the_job_stays_the_same_and_uses_no_retry_attempt
    fill(20)
    job = ActionMailer::MailDeliveryJob.new("PacedMailer", "hello", "deliver_now", args: [])
    before = job.set(queue: :urgent, priority: 7).serialize
    ActiveJob::Base.execute(before)
    same = %w[job_class job_id queue_name priority arguments executions exception_executions locale]
    assert_equal before.slice(*same), queued.first.slice(*same)
  end

  def test_the_job_sends_its_email_when_it_comes_back
    fill(10)
    run_job(PacedMailer, :hello)
    clock.pass 1
    ActiveJob::Base.execute(queued.shift.stringify_keys)
    assert_equal 1, MemoryDelivery.deliveries.size
    assert_empty queued
  end

  def test_a_mailer_that_rescues_everything_loses_no_email
    RescuingMailer.rescued = false
    fill(20)
    run_job(RescuingMailer, :hello)
    assert_rescheduled 2
    refute RescuingMailer.rescued
  end

  def test_a_custom_delivery_job_goes_back_in_the_queue
    fill(20)
    ActiveJob::Base.execute(CustomDeliveryJob.new("CustomJobMailer", "hello", "deliver_now", args: []).serialize)
    assert_rescheduled 2
    assert_empty queued.first["exception_executions"]
  end

  def test_reschedules_whatever_on_limit_says
    fill(20)
    run_job(SendingMailer, :hello)
    run_job(RaisingMailer, :hello)
    assert_empty MemoryDelivery.deliveries
    assert_equal 2, queued.size
  end

  def test_rescheduled_jobs_get_different_times
    fill(20)
    5.times { run_job(PacedMailer, :hello) }
    waits = queued.map { |job| job[:at] - Time.now.to_f }
    [2, 2.1, 2.2, 2.3, 2.4].zip(waits) { |expected, wait| assert_in_delta expected, wait }
  end

  def test_spreads_jobs_when_only_a_counted_limit_applies
    2.times { run_job(OnlyDailyMailer, :hello) }
    10.times { run_job(OnlyDailyMailer, :hello) }
    times = queued.map { |job| job[:at] }
    assert_equal 10, times.size
    assert_operator times.max - times.min, :>, 10
  end

  def test_a_mailer_that_sends_several_is_rescheduled_only_before_the_first
    fill(20)
    run_job(PacedMailer, :many, 5)
    assert_rescheduled 2
  end

  def test_a_job_inside_another_job_is_rescheduled_alone
    fill(20)
    assert_raises(ActionMailerPacer::LimitReached) { OuterJob.perform_now }
    assert_rescheduled 2
  end

  def test_follows_on_limit_when_the_queue_cannot_schedule
    adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :inline
    fill(20)
    assert_raises(ActionMailerPacer::LimitReached) { run_job(PacedMailer, :hello) }
    assert_empty MemoryDelivery.deliveries
    run_job(SendingMailer, :hello)
    assert_equal 1, MemoryDelivery.deliveries.size
  ensure
    ActiveJob::Base.queue_adapter = adapter
  end

  def test_follows_on_limit_when_the_job_refuses_to_be_queued
    fill(20)
    job = UnwillingJob.new("PacedMailer", "hello", "deliver_now", args: [])
    assert_raises(ActionMailerPacer::LimitReached) { ActiveJob::Base.execute(job.serialize) }
  end

  def test_follows_on_limit_when_sending_from_another_fiber
    fill(20)
    assert_raises(ActionMailerPacer::LimitReached) { run_job(FiberMailer, :many, 1) }
  end

  def test_an_email_larger_than_the_daily_limit_can_never_go
    four = { to: Array.new(4) { |i| "p#{i}@example.com" } }
    error = assert_raises(ActionMailerPacer::EmailTooLarge) { run_job(DailyMailer, :hello, four) }
    assert_match(/4/, error.message)
    refute_match(/example\.com/, error.message)
    assert_empty MemoryDelivery.deliveries

    run_job(DailySendingMailer, :hello, four)
    DailyMailer.hello(four).deliver_now # Outside a job the gem only counts.
    assert_equal 2, MemoryDelivery.deliveries.size
  end

  def test_adds_no_mailer_actions
    assert_equal %w[hello many nothing], PacedMailer.action_methods.to_a.sort
  end
end

class RedisMailerTest < PacerTest
  include MailerTests

  def setup
    super
    freeze_time
    TestStores.use(:redis, clock: clock)
  end
end

class DatabaseMailerTest < PacerTest
  include MailerTests

  def setup
    super
    freeze_time
    TestStores.use(:database, clock: clock)
  end
end

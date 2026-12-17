# frozen_string_literal: true

require "test_helper"

class CodeMailer < ActionMailer::Base
  default from: "from@example.com", to: "one@example.com"
  pace_deliveries :codes, limits: [{ count: 10, per: 1.second }]
  pace_expiry 1.minute

  class << self
    attr_accessor :rescued
  end
  rescue_from(Exception) { |error| self.class.rescued = error }

  def hello = mail(subject: "Secret", body: "Hello")
end

class InheritingCodeMailer < CodeMailer
end

class LastingMailer < CodeMailer
  pace_expiry nil
end

class DailyCodeMailer < CodeMailer
  pace_deliveries :daily_codes, limits: [{ count: 2, per: 1.day }]
end

class RetryingDeliveryJob < ActionMailer::MailDeliveryJob
  retry_on IOError, wait: 30
end

class RetryingCodeMailer < CodeMailer
  self.delivery_job = RetryingDeliveryJob
  rescue_from(IOError) { |error| raise error }
end

class CodeJob < ActiveJob::Base
  def perform = CodeMailer.hello.deliver_now
end

module ExpiryTests
  def setup
    super
    freeze_time
    CodeMailer.rescued = nil
    @events = []
    @log = StringIO.new
    ActionMailer::Base.logger = Logger.new(@log, level: :warn)
    @subscription = ActiveSupport::Notifications.subscribe("expired.actionmailer_pacer") { |event| @events << event.payload }
  end

  def teardown
    ActiveSupport::Notifications.unsubscribe(@subscription)
    ActionMailer::Base.logger = nil
    refute_match(/example\.com|Secret/, @events.inspect + @log.string)
    assert_nil CodeMailer.rescued
    super
  end

  def queued = ActiveJob::Base.queue_adapter.enqueued_jobs

  # Both the app's clock and the store's.
  def advance(seconds)
    travel seconds
    clock.pass seconds
  end

  # What a worker does with the next job in the queue.
  def run_next = ActiveJob::Base.execute(JSON.parse(queued.shift.select { |key, _| key.is_a?(String) }.to_json))

  def fill(seconds) = book(cost: seconds * 10, max_wait: nil)

  def book(line: nil, **options)
    limits = [ActionMailerPacer::Limit.parse({ count: 10, per: 1 })]
    ActionMailerPacer.config.store.book("codes", limits, cost: 1, max_wait: 0, line: line, **options)
  end

  def assert_dropped(mailer: "CodeMailer", **expected)
    assert_empty MemoryDelivery.deliveries
    assert_empty queued
    assert_equal 1, @events.size
    event = @events.shift
    assert_equal ["codes", mailer, :normal], event.values_at(:limit, :mailer, :priority)
    assert_kind_of String, event[:job_id]
    expected.each { |key, value| value ? assert_in_delta(value, event[key]) : assert_nil(event[key]) }
    assert_match(/Dropped an email of #{mailer}/, @log.string)
  end

  def test_sends_an_email_that_is_in_time
    CodeMailer.hello.deliver_later
    advance 59
    run_next
    assert_equal 1, MemoryDelivery.deliveries.size
    assert_empty @events
  end

  def test_drops_an_email_that_starts_too_late
    CodeMailer.hello.deliver_later
    advance 61
    run_next
    assert_dropped age: 61, wait: nil
    assert_equal 0, book.wait # It used no room.
  end

  def test_drops_an_email_at_once_when_there_is_no_room_in_time
    fill 100
    CodeMailer.hello.deliver_later
    advance 10
    run_next
    assert_dropped age: 10, wait: 90
    assert_in_delta 90, book(line: :normal).place # It did not join the line.
  end

  def test_does_not_wait_beyond_the_expiry
    CodeMailer.hello.deliver_later
    advance 57
    fill 4 # Less than max_wait.
    run_next
    assert_dropped age: 57, wait: 4
  end

  def test_an_email_that_is_put_back_goes_when_there_is_room
    fill 20
    CodeMailer.hello.deliver_later
    run_next
    assert_in_delta Time.now.to_f + 20, queued.first[:at]
    advance 20
    run_next
    assert_equal 1, MemoryDelivery.deliveries.size
    assert_empty @events
  end

  # Active Job sets the time of the job again each time it is put back.
  def test_going_back_in_the_queue_does_not_start_the_time_again
    2.times do
      fill 25
      CodeMailer.hello.deliver_later if queued.empty?
      run_next
      assert_equal 1, queued.size
      advance 25
    end
    fill 12
    run_next
    assert_dropped age: 50, wait: 12
  end

  def test_a_retry_after_an_error_does_not_start_the_time_again
    MemoryDelivery.before = ->(_) { raise IOError }
    RetryingCodeMailer.hello.deliver_later
    run_next
    assert_equal 1, queued.size
    advance 61
    run_next
    assert_dropped mailer: "RetryingCodeMailer", age: 61
  end

  def test_the_time_of_a_scheduled_email_starts_when_it_is_due
    CodeMailer.hello.deliver_later(wait: 1.hour)
    advance 1.hour + 59
    run_next
    assert_equal 1, MemoryDelivery.deliveries.size

    CodeMailer.hello.deliver_later(wait: 1.hour)
    advance 1.hour + 61
    MemoryDelivery.deliveries.clear
    run_next
    assert_dropped age: 61
  end

  # The line can be longer than the real wait, because planned places are not
  # booked. So the email comes back while there is still time.
  def test_a_line_that_is_too_long_does_not_drop_an_email
    fill 20
    book(line: :normal, cost: 1000)
    5.times { CodeMailer.hello.deliver_later }
    5.times { run_next }
    assert_empty @events
    times = queued.map { |job| job[:at] - Time.now.to_f }
    assert_equal 5, times.uniq.size
    assert(times.all? { |time| time.between?(20, 60) }, times.inspect)
    assert_in_delta 120, book(line: :normal).place # None of them joined the line.
  end

  def test_a_counted_limit
    3.times { DailyCodeMailer.hello.deliver_later }
    3.times { run_next }
    assert_equal 2, MemoryDelivery.deliveries.size
    assert_empty queued
    assert_equal ["daily_codes"], @events.map { |event| event[:limit] }
  end

  def test_a_subclass_inherits_the_expiry_and_can_turn_it_off
    InheritingCodeMailer.hello.deliver_later
    advance 61
    run_next
    assert_dropped mailer: "InheritingCodeMailer", age: 61

    LastingMailer.hello.deliver_later
    advance 1.day
    run_next
    assert_equal 1, MemoryDelivery.deliveries.size
  end

  def test_a_dropped_email_does_not_count_as_sent
    CodeMailer.hello.deliver_later
    advance 61
    fill 20
    ActionMailerPacer.in_job do |run|
      run_next
      refute_predicate run, :sent?
    end
    assert_dropped age: 61
  end

  def test_expired_mail_is_dropped_when_the_store_is_down_too
    config = ActionMailerPacer.config
    def (config.store).book(...) = raise("down")
    CodeMailer.hello.deliver_later
    advance 61
    run_next
    assert_dropped age: 61
  end

  # Only deliver_later tells when the email was meant to go.
  def test_other_emails_never_expire
    CodeJob.perform_later
    advance 61
    run_next
    CodeMailer.hello.deliver_now
    ActionMailer::MailDeliveryJob.perform_now("CodeMailer", "hello", "deliver_now", args: [])
    assert_equal 3, MemoryDelivery.deliveries.size
    assert_empty @events
  end

  def test_adds_nothing_to_jobs_without_an_expiry
    fill 20
    LastingMailer.hello.deliver_later
    run_next
    refute_includes queued.first.keys.map(&:to_s), "actionmailer_pacer_due_at"
  end
end

class RedisExpiryTest < PacerTest
  include ExpiryTests

  def setup
    super
    TestStores.use(:redis, clock: clock)
  end
end

class DatabaseExpiryTest < PacerTest
  include ExpiryTests

  def setup
    super
    TestStores.use(:database, clock: clock)
  end
end

# frozen_string_literal: true

require "test_helper"

class EventMailer < ActionMailer::Base
  default from: "from@example.com", to: "one@example.com"
  pace_deliveries :events, limits: [{ count: 10, per: 1.second }, { count: 1000, per: 1.day }], max_wait: 0.3
  def hello(headers = {}) = mail(subject: "Secret", body: "Hello", **headers)
end

class SendingEventMailer < EventMailer
  pace_deliveries :events, limits: [{ count: 10, per: 1.second }, { count: 1000, per: 1.day }], max_wait: 0.3, on_limit: :send
end

class EventJob < ActiveJob::Base
  def perform(mailer, headers = {}) = mailer.constantize.hello(headers).deliver_now
end

class EventsTest < PacerTest
  def setup
    super
    TestStores.use(:redis)
    @events = []
    @subscription = ActiveSupport::Notifications.subscribe(/\.actionmailer_pacer\z/) { |event| @events << event }
  end

  def teardown
    ActiveSupport::Notifications.unsubscribe(@subscription)
    refute_match(/example\.com|Secret/, @events.map(&:payload).inspect)
  end

  def fill(tenths) = EventMailer.hello(to: Array.new(tenths) { |i| "p#{i}@example.com" }).deliver_now

  def assert_event(name, **expected)
    assert_equal ["#{name}.actionmailer_pacer"], @events.map(&:name)
    payload = @events.first.payload
    assert_equal({ limit: "events", mailer: "EventMailer", priority: :normal, **expected },
                 payload.slice(:limit, :mailer, :priority, *expected.keys))
    payload
  end

  def test_nothing_happens_when_there_is_room
    run_job(EventMailer, :hello)
    assert_empty @events
  end

  def test_wait
    fill(2)
    run_job(EventMailer, :hello)
    payload = assert_event("wait")
    assert_in_delta 0.2, payload[:wait], 0.1
    assert_operator @events.first.duration, :>=, payload[:wait] * 1000
  end

  def test_reschedule
    fill(20)
    run_job(EventMailer, :hello)
    payload = assert_event("reschedule")
    assert_in_delta 2, payload[:wait], 0.2
    assert_equal ActiveJob::Base.queue_adapter.enqueued_jobs.first["job_id"], payload[:job_id]
  end

  def test_limit_reached_and_raised
    fill(20)
    assert_raises(ActionMailerPacer::LimitReached) { EventJob.perform_now("EventMailer") }
    assert_in_delta 2, assert_event("limit_reached", sent: false)[:wait], 0.2
  end

  def test_limit_reached_and_sent
    fill(20)
    EventJob.perform_now("SendingEventMailer")
    assert_event("limit_reached", mailer: "SendingEventMailer", sent: true)
  end

  def test_an_email_that_is_too_large
    addresses = Array.new(1001) { |i| "p#{i}@example.com" }
    assert_raises(ActionMailerPacer::EmailTooLarge) { EventJob.perform_now("EventMailer", { to: addresses }) }
    assert_event("limit_reached", sent: false, wait: nil)
  end

  def test_the_queue_cannot_schedule
    adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :inline
    fill(20)
    run_job(SendingEventMailer, :hello)
    assert_event("limit_reached", mailer: "SendingEventMailer", sent: true)
  ensure
    ActiveJob::Base.queue_adapter = adapter
  end

  def test_store_error
    ActionMailerPacer.reset!
    TestStores.use(:redis, client: Redis.new(url: "redis://127.0.0.1:#{Servers.free_port}/0"))
    run_job(EventMailer, :hello)
    assert_kind_of Redis::CannotConnectError, assert_event("store_error", sent: true)[:error]
  end

  def test_store_error_that_raises
    ActionMailerPacer.reset!
    TestStores.use(:redis, client: Redis.new(url: "redis://127.0.0.1:#{Servers.free_port}/0"))
    ActionMailerPacer.config.on_store_error = :raise
    assert_raises(ActionMailerPacer::StoreError) { run_job(EventMailer, :hello) }
    assert_event("store_error", sent: false)
  end
end

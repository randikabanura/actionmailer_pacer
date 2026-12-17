# frozen_string_literal: true

require "test_helper"

class NewsMailer < ActionMailer::Base
  default from: "from@example.com", to: "one@example.com"
  pace_deliveries :shared, limits: [{ count: 100, per: 1.second }, { count: 5, per: 1.day, reserve: 2 }]
  def hello(headers = {}) = mail(subject: "Secret", body: "Hello", **headers)
end

class PasswordMailer < NewsMailer
  pace_priority :high
end

class WelcomeMailer < PasswordMailer
end

module PriorityTests
  def queued = ActiveJob::Base.queue_adapter.enqueued_jobs

  def test_high_priority_mail_can_use_the_reserve
    5.times { run_job(NewsMailer, :hello) }
    assert_equal 3, MemoryDelivery.deliveries.size
    assert_equal 2, queued.size

    run_job(PasswordMailer, :hello)
    run_job(WelcomeMailer, :hello) # Inherits the priority.
    assert_equal 5, MemoryDelivery.deliveries.size
    run_job(PasswordMailer, :hello)
    assert_equal 5, MemoryDelivery.deliveries.size
    assert_equal 3, queued.size
  end

  def test_high_priority_mail_does_not_free_room_for_normal_mail
    3.times { run_job(PasswordMailer, :hello) }
    run_job(NewsMailer, :hello)
    assert_equal 1, queued.size
  end

  def test_normal_mail_larger_than_its_share_can_never_go
    four = { to: Array.new(4) { |i| "p#{i}@example.com" } }
    assert_raises(ActionMailerPacer::EmailTooLarge) { run_job(NewsMailer, :hello, four) }
    run_job(PasswordMailer, :hello, four)
    assert_equal 1, MemoryDelivery.deliveries.size
  end

  def test_usage
    2.times { run_job(NewsMailer, :hello) }
    second, day = ActionMailerPacer.usage(:shared)

    assert_equal [:spaced, 100, 1], [second.mode, second.count, second.per]
    assert_equal [:counted, 5, 86_400, 2], [day.mode, day.count, day.per, day.reserve]
    assert_equal [2, 1, 3], [day.used, day.left, day.left_for_high_priority]

    4.times { PasswordMailer.hello.deliver_now } # Outside a job it can go over.
    day = ActionMailerPacer.usage("shared").last
    assert_equal [6, 0, 0], [day.used, day.left, day.left_for_high_priority]
  end

  def test_usage_of_an_unknown_limit
    error = assert_raises(ActionMailerPacer::ConfigurationError) { ActionMailerPacer.usage(:nope) }
    assert_match(/nope/, error.message)
  end
end

class RedisPriorityTest < PacerTest
  include PriorityTests

  def setup
    super
    TestStores.use(:redis, clock: clock)
  end
end

class DatabasePriorityTest < PacerTest
  include PriorityTests

  def setup
    super
    TestStores.use(:database, clock: clock)
  end
end

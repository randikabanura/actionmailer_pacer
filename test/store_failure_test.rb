# frozen_string_literal: true

require "test_helper"

class FailureMailer < ActionMailer::Base
  default from: "from@example.com"
  pace_deliveries :failures, limits: [{ count: 50, per: 1.second }]
  def hello(to) = mail(to: to, subject: "Secret subject", body: "Hello")
end

class StoreFailureTest < PacerTest
  class Reports
    attr_reader :all

    def initialize = @all = []
    def report(error, **details) = @all << [error, details]
  end

  def setup
    super
    @reports = Reports.new
    ActiveSupport.error_reporter.subscribe(@reports)
    @log = StringIO.new
    ActionMailer::Base.logger = Logger.new(@log, level: :warn)
  end

  def teardown
    ActiveSupport.error_reporter.unsubscribe(@reports)
    ActionMailer::Base.logger = nil
  end

  def assert_reported(count)
    assert_equal count, @reports.all.size
    assert(@reports.all.all? { |_, details| details[:handled] })
    assert_match(/actionmailer_pacer/, @log.string)
    # Rails itself adds the job to the context, so leave that out.
    ours = @reports.all.map { |error, details| [error.message, details[:context].except(:job)] }
    refute_match(/example\.com|Secret/, @log.string + ours.inspect)
  end

  def test_stopping_redis_halfway_loses_no_email
    redis = Servers::Redis.new
    TestStores.use(:redis, client: Redis.new(url: redis.url))
    20.times do |i|
      redis.stop if i == 10
      run_job(FailureMailer, :hello, "p#{i}@example.com")
    end
    assert_equal Array.new(20) { |i| "p#{i}@example.com" }, MemoryDelivery.recipients
    assert_reported 10
  ensure
    redis&.stop
  end

  def test_losing_the_table_halfway_loses_no_email
    TestStores.use(:database)
    connection = ActiveRecord::Base.connection
    20.times do |i|
      connection.rename_table(:actionmailer_pacer_counters, :gone) if i == 10
      run_job(FailureMailer, :hello, "p#{i}@example.com")
    end
    assert_equal 20, MemoryDelivery.deliveries.size
    assert_reported 10
  ensure
    connection&.rename_table(:gone, :actionmailer_pacer_counters)
  end

  def test_can_raise_instead
    TestStores.use(:redis, client: Redis.new(url: "redis://127.0.0.1:#{Servers.free_port}/0"))
    ActionMailerPacer.config.on_store_error = :raise
    error = assert_raises(ActionMailerPacer::StoreError) { run_job(FailureMailer, :hello, "a@example.com") }
    assert_kind_of Redis::CannotConnectError, error.cause
    assert_empty MemoryDelivery.deliveries
  end

  def test_a_missing_store_is_a_setup_mistake_not_an_outage
    assert_raises(ActionMailerPacer::ConfigurationError) { run_job(FailureMailer, :hello, "a@example.com") }
  end
end

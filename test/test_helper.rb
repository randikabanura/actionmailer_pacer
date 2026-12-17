# frozen_string_literal: true

ENV["RAILS_ENV"] = "test"

require "logger"
require "active_record"
require "action_mailer"
require "active_job"
require "active_support/testing/time_helpers"
require "connection_pool"
require "redis"
require "redis-client"
require "minitest/autorun"
require "actionmailer_pacer"
require "rails/generators"
require "generators/actionmailer_pacer/install/install_generator"
require "actionmailer_pacer/redis_store"
require "actionmailer_pacer/database_store"
require_relative "support/servers"
require_relative "support/fake_smtp_server"
require_relative "support/stopped_clock"

ActionMailer::Base.logger = nil
ActiveJob::Base.logger = nil
ActiveJob::Base.queue_adapter = :test

# Delivery method that keeps emails in memory. Action Mailer's own :test method
# would not do, because the gem ignores it.
class MemoryDelivery
  class << self
    attr_accessor :before
    def deliveries = @deliveries ||= []
    def recipients = deliveries.flat_map { |_, mail| mail.destinations }
    def times = deliveries.map(&:first)
  end

  attr_reader :settings

  def initialize(settings) = @settings = settings

  def deliver!(mail)
    self.class.before&.call(mail)
    self.class.deliveries << [Process.clock_gettime(Process::CLOCK_MONOTONIC), mail]
  end
end
ActionMailer::Base.add_delivery_method :memory, MemoryDelivery
ActionMailer::Base.delivery_method = :memory

# The first email loads a lot of code, which takes longer than some tests allow
# on a slow machine. So send one before they start.
class WarmUpMailer < ActionMailer::Base
  def hello = mail(from: "from@example.com", to: "to@example.com", subject: "Hi", body: "Hello")
end
ActiveJob::Base.execute(
  ActionMailer::MailDeliveryJob.new("WarmUpMailer", "hello", "deliver_now", args: []).serialize
)
MemoryDelivery.deliveries.clear

module TestStores
  DIR = Dir.mktmpdir
  OWNER = Process.pid

  class << self
    # TEST_REDIS_URL and TEST_DATABASE_URL point the tests at other servers.
    # Only this gem's own keys and table are touched there.
    def redis_url = @redis_url ||= ENV["TEST_REDIS_URL"] || (@redis = Servers::Redis.new).url
    def database_url = ENV["TEST_DATABASE_URL"] || "sqlite3:#{DIR}/test.sqlite3"

    # Protocol 2, because redis-client's default needs Redis 6.
    def redis_client = RedisClient.new(url: redis_url, protocol: 2)
    def redis_version = Gem::Version.new(redis_client.call("INFO", "server")[/redis_version:(\S+)/, 1])

    # Uses the real time, unless there is a +clock+.
    def use(store, client: nil, clock: nil)
      case store
      when :redis
        client ||= clock&.redis || ConnectionPool.new(size: 10) { Redis.new(url: redis_url) }
        ActionMailerPacer.configure { |config| config.redis = client }
      when :database
        prepare_database
        ActionMailerPacer.configure { |config| config.database = :primary }
        clock&.stop(ActionMailerPacer.config.store)
      end
    end

    def clear
      redis = redis_client
      keys = redis.call("KEYS", "actionmailer_pacer:*")
      redis.call("DEL", *keys) if keys.any?
      redis.close
      ActiveRecord::Base.connection.execute("DELETE FROM actionmailer_pacer_counters") if @database_ready
    end

    def postgresql? = database_url.start_with?("postgres")
    def sqlite? = database_url.start_with?("sqlite3")
    def sqlite_options = sqlite? ? { "timeout" => 5000 } : {}

    def prepare_database
      return if @database_ready

      ActiveRecord::Base.configurations = {
        "test" => { "primary" => { "url" => database_url, "pool" => 20, **sqlite_options } }
      }
      ActiveRecord::Base.establish_connection(:primary)
      ActiveRecord::Base.connection.drop_table(:actionmailer_pacer_counters, if_exists: true)
      # The table comes from the same migration that users get.
      ActionMailerPacer::Generators::InstallGenerator.start(["--quiet"], destination_root: DIR)
      require Dir["#{DIR}/db/migrate/*.rb"].first
      ActiveRecord::Migration.suppress_messages { CreateActionmailerPacerCounters.migrate(:up) }
      @database_ready = true
    end

    def stop
      return unless Process.pid == OWNER

      @redis&.stop
      FileUtils.remove_entry(DIR)
    end
  end
end
Minitest.after_run { TestStores.stop }

class PacerTest < Minitest::Test
  include ActiveSupport::Testing::TimeHelpers

  attr_reader :clock

  def setup
    @clock = StoppedClock.new
    ActionMailerPacer.reset!
    TestStores.clear
    MemoryDelivery.deliveries.clear
    MemoryDelivery.before = nil
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
  end

  private

  def elapsed
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  end

  # Runs an Action Mailer delivery job the way a worker would.
  def run_job(mailer, action, *args)
    ActiveJob::Base.execute(
      ActionMailer::MailDeliveryJob.new(mailer.name, action.to_s, "deliver_now", args: args).serialize
    )
  end
end

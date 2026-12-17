# frozen_string_literal: true

# Replaces the clock of a store. It stands still until a test moves it, so a slow
# machine cannot change the outcome. The stores' real script and SQL still run.
class StoppedClock
  attr_accessor :now # In microseconds.

  def initialize = @now = (Time.now.to_f * 1_000_000).to_i
  def pass(seconds) = @now += (seconds * 1_000_000).round

  # Returns a Redis client whose scripts see this clock.
  def redis = Redis.new(self, RedisClient.config(url: TestStores.redis_url, protocol: 2).new_pool(size: 10))

  def stop(database_store)
    clock = self
    database_store.define_singleton_method(:clock) { clock.now.to_s }
    database_store
  end

  class Redis
    SCRIPTS = [ActionMailerPacer::RedisStore::BOOK, ActionMailerPacer::RedisStore::USAGE,
               ActionMailerPacer::RedisStore::PAUSE].freeze

    def initialize(clock, client)
      @clock = clock
      @client = client
    end

    def call(command, *arguments)
      return @client.call(command, *arguments) unless command == "EVALSHA"

      source = SCRIPTS.find { |script| script.sha == arguments.first }.source
      @client.call("EVAL", with_stopped_clock(source), *arguments.drop(1))
    end

    private

    def with_stopped_clock(source)
      now = @clock.now
      source.sub("redis.call('TIME')", "{#{now / 1_000_000}, #{now % 1_000_000}}")
            # Keys expire in real time, so keep them for a day longer.
            .gsub(/(redis\.call\('PEXPIRE', [\w.]+, |'PX', )/, '\1 86400000 + ')
    end
  end
end

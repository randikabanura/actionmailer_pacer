# frozen_string_literal: true

module ActionMailerPacer
  class Configuration
    # The longest time in seconds to wait inside a job. Default 5.
    attr_reader :max_wait

    # The longest time frame in seconds that is spaced when a limit has no +mode+.
    # Longer ones are counted. Default 60; with 0, all are counted. Mailers read
    # it when they load, so set it in an initializer.
    attr_reader :spaced_up_to

    # What to do when the wait is longer than +max_wait+ and the job cannot go
    # back in the queue, because that would repeat other work or other emails:
    # [:auto]  send if this job has already sent an email, otherwise raise
    # [:raise] raise LimitReached
    # [:send]  send anyway and count the email
    attr_reader :on_limit

    # What to do when Redis or the database fails: +:send+ (default) or +:raise+.
    attr_reader :on_store_error

    # What to do outside a background job: +:count+ (default) counts the email
    # without waiting, +:wait+ treats it as if it were in a job.
    attr_reader :outside_jobs

    # A lambda that recognizes the provider's "too fast" errors. Takes an error and
    # returns how many seconds to pause all mail under the same limit name, or nil
    # for any other error. Not set by default.
    attr_reader :throttled_by

    def initialize
      @max_wait = 5.0
      @spaced_up_to = 60.0
      @on_limit = :auto
      @on_store_error = :send
      @outside_jobs = :count
    end

    def max_wait=(value)
      @max_wait = Settings.seconds(:max_wait, value)
    end

    def spaced_up_to=(value)
      @spaced_up_to = Settings.seconds(:spaced_up_to, value)
    end

    def on_limit=(value)
      @on_limit = Settings.one_of(:on_limit, value, Settings::ON_LIMIT)
    end

    def on_store_error=(value)
      @on_store_error = Settings.one_of(:on_store_error, value, %i[send raise])
    end

    def outside_jobs=(value)
      @outside_jobs = Settings.one_of(:outside_jobs, value, %i[count wait])
    end

    def throttled_by=(value)
      @throttled_by = Settings.callable(:throttled_by, value)
    end

    # Keeps the counts in Redis. Takes a +Redis+ or +RedisClient+, also one for
    # Redis Cluster, or a connection pool of either.
    def redis=(client)
      raise ConfigurationError, "redis must be a Redis client, not nil" if client.nil?

      require_relative "redis_store"
      use_store RedisStore.new(client)
    end

    # Keeps the counts in a SQL database. Takes a name from database.yml.
    def database=(name)
      unless name.is_a?(Symbol) || name.is_a?(String)
        raise ConfigurationError, "database must be a name from database.yml, not #{name.inspect}"
      end

      require_relative "database_store"
      use_store DatabaseStore.new(name.to_sym)
    end

    def store # :nodoc:
      @store || raise(ConfigurationError, "ActionMailerPacer needs a store: set config.redis or config.database")
    end

    def check_store!(environment) # :nodoc:
      @store&.check!(environment)
    end

    private

    def use_store(store)
      if @store && @store.class != store.class
        raise ConfigurationError, "set config.redis or config.database, not both"
      end

      @store = store
    end
  end
end

# frozen_string_literal: true

require "active_record"

module ActionMailerPacer
  # Keeps the counts in a SQL database. The rows, by limit_key:
  #
  # [lock:NAME]            locked while booking any limit of that name; MySQL has
  #                        one row, all:lock, for all names
  # [spaced:PERIOD:NAME]   value is the time from which the next email may go
  # [counted:PERIOD:NAME]  one row per block, value is the emails sent in it
  # [line:...]             the same two, for what refused jobs plan to send later
  #
  # The arithmetic is the same as in book.lua, which explains it.
  class DatabaseStore # :nodoc:
    # Has its own connections. On the app's connection, an open transaction would
    # hold the lock until it ends, and a rollback would undo the booking.
    class Record < ActiveRecord::Base
      self.abstract_class = true
    end

    class Counter < Record
      self.table_name = "actionmailer_pacer_counters"
    end

    # The database's current time in microseconds. Not NOW(), which in PostgreSQL
    # is when the transaction began, before it waited for the lock.
    CLOCKS = {
      /postg/ => "CAST(EXTRACT(EPOCH FROM clock_timestamp()) * 1000000 AS bigint)",
      /mysql|trilogy/ => "TIMESTAMPDIFF(MICROSECOND, '1970-01-01', UTC_TIMESTAMP(6))",
      /sqlite/ => "CAST(strftime('%s', 'now') AS INTEGER) * 1000000 + " \
                  "CAST(substr(strftime('%f', 'now'), 4) AS INTEGER) * 1000"
    }.freeze

    # One limit's rows: what is booked, and the line of refused jobs.
    Tally = Struct.new(:limit, :name, :line) do
      def key = "#{limit.key}:#{name}"
      def line_key = "line:#{line || :normal}:#{key}"

      private

      def write(key, block, value, exists:)
        if exists
          Counter.where(limit_key: key, block: block).update_all(value: value)
        else
          Counter.insert_all([{ limit_key: key, block: block, value: value }])
        end
      end
    end

    class SpacedTally < Tally
      def load(rows, now)
        @now = now
        @free_at = rows.dig(key, 0)
        @line_at = rows.dig(line_key, 0)
      end

      def room_at(_cost) = [@free_at || 0, @now].max
      def place(_cost) = @line_at || 0
      def furthest_place = nil
      def used = ([(@free_at || 0) - @now, 0].max * limit.count).ceildiv(limit.period_us)

      def book(cost, send_at)
        write(key, 0, [send_at, @free_at || 0].max + interval(cost), exists: @free_at)
      end

      def join_line(cost, place)
        write(line_key, 0, place + interval(cost), exists: @line_at)
      end

      private

      def interval(cost) = (cost * limit.period_us).ceildiv(limit.count)
    end

    class CountedTally < Tally
      def load(rows, now)
        @now = now
        @booked, @old = rows.fetch(key, {}).partition { |block, _| expires_at(block) > now }
        @line, @old_line = rows.fetch(line_key, {}).partition { |block, _| block >= now / limit.block_us }
      end

      def room_at(cost) = first_room(@booked, cost)
      def place(cost) = first_room(@booked + @line, cost)
      def furthest_place = @now + limit.period_us + limit.block_us
      def used = @booked.sum(&:last)

      def book(cost, send_at) = add(key, @booked, @old, cost, send_at)
      def join_line(cost, place) = add(line_key, @line, @old_line, cost, place)

      private

      def expires_at(block) = ((block + 1) * limit.block_us) + limit.period_us

      def first_room(blocks, cost)
        too_many = blocks.sum(&:last) + cost - limit.count
        blocks.sort.reduce(@now) do |at, (block, emails)|
          break at unless too_many.positive?

          too_many -= emails
          [at, expires_at(block)].max
        end
      end

      def add(key, blocks, old, cost, time)
        Counter.where(limit_key: key, block: old.map(&:first)).delete_all if old.any?
        block = time / limit.block_us
        emails = blocks.to_h[block]
        write(key, block, (emails || 0) + cost, exists: emails)
      end
    end

    TALLIES = { spaced: SpacedTally, counted: CountedTally }.freeze

    def initialize(database)
      @database = database
      @mutex = Mutex.new
    end

    # Finds a wrong name when the app starts, without connecting.
    def check!(environment)
      return if ActiveRecord::Base.configurations.configs_for(env_name: environment, name: @database.to_s)

      raise ConfigurationError, "config.database is #{@database.inspect}, but database.yml has no such database " \
                                "for #{environment}"
    end

    # A refused email joins the +line+, +:normal+ or +:high+, if there is one.
    def book(name, limits, cost:, max_wait:, line: nil)
      tallies = tallies(name, limits, line)
      max_wait_us = max_wait && (max_wait * 1_000_000).round

      with_connection do |connection|
        retry_once_when_locked do
          with_lock(connection, lock_key(name)) { |now| book_or_refuse(tallies, now, cost, max_wait_us) }
        end
      end
    end

    # Returns the number of emails used for each limit.
    def used(name, limits)
      tallies = tallies(name, limits)
      with_connection do |connection|
        load_rows(tallies, connection.select_value("SELECT #{clock}").to_i)
      end
      tallies.map(&:used)
    end

    private

    def tallies(name, limits, line = nil)
      limits.map { |limit| TALLIES.fetch(limit.mode).new(limit, name, line) }
    end

    # A deadlock or a busy SQLite file rolls back the booking, so trying again is
    # safe. Before Rails 8, the first write on a new SQLite connection can fail
    # this way at once, without waiting for its timeout.
    def retry_once_when_locked
      retried = false
      begin
        yield
      rescue ActiveRecord::StatementInvalid => e
        locked = e.is_a?(ActiveRecord::TransactionRollbackError) || e.cause.class.name == "SQLite3::BusyException"
        raise if retried || !locked

        retried = true
        retry
      end
    end

    # MySQL can also lock rows and gaps next to those a query needs. Two senders
    # could then wait for each other, so there they all take the same lock first.
    # Its key sorts before all others, so no row is ever added in the gap before it.
    def lock_key(name) = mysql? ? "all:lock" : "lock:#{name}"

    # By default, a MySQL transaction keeps seeing the data as it was at its first
    # read. Rails can read the table's structure before we have the lock, and the
    # counts would then be from before the other senders' bookings. A transaction
    # that is already open, as in an app's tests, keeps its own level.
    def isolation(connection) = (:read_committed if mysql? && !connection.transaction_open?)

    def mysql? = adapter.match?(/mysql|trilogy/)

    # Yields the time after getting the lock.
    def with_lock(connection, key, create: true, &block)
      lock_row = Counter.where(limit_key: key, block: 0)

      result = Counter.transaction(isolation: isolation(connection)) do
        # Starting with a write takes the lock in every database. SQLite has no
        # SELECT FOR UPDATE, and fails when a transaction turns from read to write.
        next if lock_row.update_all("value = value").zero?

        block.call(lock_row.lock.pick(Arel.sql(clock)))
      end
      return result if result
      raise Error, "the row for #{key} is missing" unless create

      Counter.insert_all([{ limit_key: key }])
      with_lock(connection, key, create: false, &block)
    end

    def book_or_refuse(tallies, now, cost, max_wait_us)
      load_rows(tallies, now)
      send_at = tallies.map { |tally| tally.room_at(cost) }.max
      wait = send_at - now

      if max_wait_us.nil? || wait <= max_wait_us
        tallies.each { |tally| tally.book(cost, max_wait_us ? send_at : now) }
        Booking.from_us(booked: true, wait: wait)
      else
        place = join(tallies, cost, send_at) - now if tallies.first.line
        Booking.from_us(booked: false, wait: wait, place: place)
      end
    end

    # Returns the time at which the job should come back.
    def join(tallies, cost, send_at)
      place = [send_at, *tallies.map { |tally| tally.place(cost) }].max
      furthest = [send_at, tallies.filter_map(&:furthest_place).max || place].max
      return furthest if place > furthest

      tallies.each { |tally| tally.join_line(cost, place) }
      place
    end

    def load_rows(tallies, now)
      keys = tallies.flat_map { |tally| [tally.key, tally.line_key] }
      # { limit_key => { block => value } }
      rows = Hash.new { |hash, key| hash[key] = {} }
      Counter.where(limit_key: keys).pluck(:limit_key, :block, :value).each do |key, block, value|
        rows[key][block] = value
      end
      tallies.each { |tally| tally.load(rows, now) }
    end

    def with_connection(&block)
      connect
      Record.connected_to(role: ActiveRecord.writing_role, prevent_writes: false) do
        # Gives the connection back at once, so it is not kept while waiting.
        Record.connection_pool.with_connection do |connection|
          let_other_threads_run(connection) if sqlite_before_rails_8?
          Counter.uncached { block.call(connection) }
        end
      end
    end

    def sqlite_before_rails_8?
      ActiveRecord.version < Gem::Version.new("8.0") && adapter.include?("sqlite")
    end

    # Before Rails 8, a thread that waits for SQLite's lock stops all others, also
    # the one that has the lock. Sleeping in Ruby lets them continue.
    def let_other_threads_run(connection)
      timeout = (Record.connection_db_config.configuration_hash[:timeout] || 5000).to_i / 1000.0
      deadline = nil

      connection.raw_connection.busy_handler do |count|
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        deadline = now + timeout if count.zero?
        sleep(0.001)
        now < deadline
      end
    end

    def connect
      @mutex.synchronize do
        next if @connected

        Record.connects_to(database: { ActiveRecord.writing_role => @database })
        @connected = true
      end
    end

    def adapter = Record.connection_db_config.adapter

    def clock
      @clock ||= CLOCKS.find { |pattern, _| pattern.match?(adapter) }&.last ||
                 raise(Error, "the #{adapter} database adapter is not supported")
    end
  end
end

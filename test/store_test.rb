# frozen_string_literal: true

require "test_helper"

module StoreHelpers
  TEN_PER_SECOND = ActionMailerPacer::Limit.parse({ count: 10, per: 1 })

  def book(*limits, cost: 1, max_wait: 5, name: "ses", **options)
    limits = [TEN_PER_SECOND] if limits.empty?
    ActionMailerPacer.config.store.book(name, limits, cost: cost, max_wait: max_wait, **options)
  end

  def place(*limits, line: :normal, **options) = book(*limits, max_wait: 0, line: line, **options).place

  def counted(count, per) = ActionMailerPacer::Limit.parse({ count: count, per: per, mode: :counted })

  def used(*limits) = ActionMailerPacer.config.store.used("ses", limits)
end

# Every store must pass these. The clock stands still until a test moves it.
module StoreTests
  include StoreHelpers

  # Room on a counted limit can come back up to one block late.
  BLOCK = 1 / 288.0

  def assert_waits(expected, actual)
    assert_equal expected.size, actual.size
    expected.zip(actual) { |wait, actual_wait| assert_in_delta wait, actual_wait }
  end

  def assert_counted_wait(expected, actual, period: 1)
    assert_includes (expected - 0.001)..(expected + (period * BLOCK) + 0.001), actual
  end

  def test_first_email_goes_at_once
    booking = book
    assert booking.booked?
    assert_equal 0, booking.wait
  end

  def test_emails_are_spaced_evenly
    assert_waits [0, 0.1, 0.2, 0.3, 0.4], Array.new(5) { book.wait }
  end

  def test_cost_moves_the_next_email_further_away
    book(cost: 5)
    assert_in_delta 0.5, book.wait
  end

  def test_an_email_larger_than_the_limit_goes_through_and_the_next_one_waits
    assert_equal 0, book(cost: 20).wait
    assert_in_delta 2, book.wait
  end

  def test_refuses_and_books_nothing_when_the_wait_is_too_long
    book(cost: 20)
    3.times do
      booking = book(max_wait: 1)
      refute booking.booked?
      assert_in_delta 2, booking.wait
    end
  end

  def test_no_max_wait_always_books
    book(cost: 20)
    assert book(cost: 10, max_wait: nil).booked?
    assert_in_delta 3, book.wait
  end

  def test_unused_time_is_not_saved_up
    book
    clock.pass 0.5
    assert_waits [0, 0.1], Array.new(2) { book.wait }
  end

  def test_names_are_separate
    book(cost: 20)
    assert_equal 0, book(name: "other").wait
  end

  def test_parallel_bookings_never_share_a_slot
    slots = Array.new(8) do
      Thread.new { Array.new(5) { book(max_wait: nil).wait } }
    end.flat_map(&:value)
    assert_waits Array.new(40) { |i| i * 0.1 }, slots.sort
  end

  # Counted limits

  def test_a_counted_limit_lets_emails_go_at_once_until_it_is_used_up
    daily = counted(5, 1.day)
    assert_equal [0] * 5, Array.new(5) { book(daily).wait }
    refused = book(daily)
    refute refused.booked?
    # A day, and up to one block of 5 minutes more.
    assert_includes 86_390..86_700, refused.wait
  end

  def test_a_counted_limit_adds_up_the_cost
    daily = counted(10, 1.day)
    assert book(daily, cost: 7).booked?
    refute book(daily, cost: 4).booked?
    assert book(daily, cost: 3).booked?
    refute book(daily).booked?
  end

  def test_a_counted_limit_frees_room_as_emails_get_old_enough
    limit = counted(2, 1)
    book(limit)
    clock.pass 0.5
    book(limit)
    first = book(limit, max_wait: 0)
    refute first.booked?
    assert_counted_wait 0.5, first.wait
    clock.pass first.wait
    assert book(limit, max_wait: 0).booked?
    # The second email is still inside the last second.
    second = book(limit, max_wait: 0)
    refute second.booked?
    assert_counted_wait 1 - first.wait, second.wait
  end

  def test_the_wait_is_long_enough_for_the_whole_cost
    limit = counted(10, 2)
    book(limit, cost: 3)
    clock.pass 0.5
    book(limit, cost: 7)
    assert_counted_wait 1.5, book(limit, cost: 3, max_wait: 0).wait, period: 2
    assert_counted_wait 2, book(limit, cost: 4, max_wait: 0).wait, period: 2
  end

  def test_a_short_wait_for_a_counted_limit_is_booked_ahead
    limit = counted(1, 1)
    book(limit)
    first, second = Array.new(2) { book(limit).wait }
    assert_counted_wait 1, first
    assert_counted_wait first + 1, second
  end

  def test_no_second_ever_holds_more_than_a_counted_limit_allows
    limit = counted(10, 1)
    waits = Array.new(8) do
      Thread.new { Array.new(5) { book(limit, max_wait: 10).wait } }
    end.flat_map(&:value).sort
    assert(waits.each_cons(11).all? { |group| group.last - group.first >= 1 }, waits.inspect)
    assert_operator waits.last, :<, 3.1
  end

  def test_no_max_wait_books_beyond_a_counted_limit
    daily = counted(5, 1.day)
    assert book(daily, cost: 9, max_wait: nil).booked?
    refute book(daily).booked?
  end

  # Several limits

  def test_a_used_up_daily_limit_books_nothing_on_the_other_limit
    daily = counted(1, 1.day)
    book(TEN_PER_SECOND, daily)
    clock.pass 0.15
    3.times { refute book(TEN_PER_SECOND, daily).booked? }
    assert_equal 0, book(TEN_PER_SECOND).wait
  end

  def test_a_full_per_second_limit_books_nothing_on_the_daily_limit
    daily = counted(2, 1.day)
    book(TEN_PER_SECOND, cost: 20)
    3.times { refute book(TEN_PER_SECOND, daily, max_wait: 1).booked? }
    2.times { assert book(daily).booked? }
    refute book(daily).booked?
  end

  def test_the_longest_wait_wins
    book(TEN_PER_SECOND, cost: 5)
    assert_in_delta 0.5, book(counted(5, 1.day), TEN_PER_SECOND).wait
    limit = counted(1, 1)
    book(limit, name: "other")
    wait = book(TEN_PER_SECOND, limit, name: "other").wait
    assert_counted_wait 1, wait
    # The per-second limit continues from when that email goes.
    assert_in_delta wait + 0.1, book(TEN_PER_SECOND, name: "other").wait
  end

  # Places in line

  def test_gives_a_place_only_when_asked_and_refused
    assert_nil book(line: :normal).place
    book(cost: 20)
    assert_nil book(max_wait: 0).place
  end

  def test_places_on_a_spaced_limit_follow_each_other
    book(cost: 20)
    assert_waits [2, 2.2, 2.4], Array.new(3) { place(cost: 2) }
  end

  def test_standing_in_line_books_nothing
    daily = counted(1, 1.day)
    book(daily, cost: 1)
    5.times { place(TEN_PER_SECOND, daily) }
    assert_equal 0, book(TEN_PER_SECOND).wait
    assert_in_delta 86_400, book(daily).wait, 301
  end

  def test_places_on_a_counted_limit_follow_the_room_that_comes_free
    limit = counted(4, 2)
    book(limit, cost: 2)
    clock.pass 0.5
    book(limit, cost: 2)
    places = Array.new(4) { place(limit) }
    [1.5, 1.5, 2, 2].zip(places) { |expected, place| assert_counted_wait expected, place, period: 2 }
  end

  def test_the_other_limits_spread_the_places
    daily = counted(3, 1.day)
    book(daily, cost: 3)
    places = Array.new(3) { place(TEN_PER_SECOND, daily) }
    assert_includes 86_390..86_701, places.first
    places.each_cons(2) { |a, b| assert_in_delta 0.1, b - a }
  end

  def test_a_place_is_at_most_one_time_frame_away
    daily = counted(3, 1.day)
    book(daily, cost: 3)
    places = Array.new(10) { place(daily) }
    assert_operator places.max, :<=, 86_701
  end

  def test_high_priority_mail_has_its_own_line
    book(cost: 20)
    5.times { place(cost: 10) }
    assert_waits [2, 2.1], Array.new(2) { place(line: :high) }
    assert_in_delta 7, place
  end

  def test_a_place_that_is_too_late_is_not_taken
    daily = counted(3, 1.day)
    { "spaced" => [TEN_PER_SECOND], "counted" => [daily], "both" => [TEN_PER_SECOND, daily] }.each do |name, limits|
      book(*limits, name: name, cost: 20, max_wait: nil)
      first = place(*limits, name: name, longest_place: 1)
      assert_operator first, :>=, 2
      assert_equal first, place(*limits, name: name, longest_place: 1)
      assert_equal first, place(*limits, name: name, longest_place: 100_000)
      assert_operator place(TEN_PER_SECOND, *limits.drop(1), name: name), :>, first unless name == "counted"
    end
  end

  # Pauses

  def pause(seconds, name: "ses") = ActionMailerPacer.config.store.pause(name, seconds)

  def test_nothing_goes_during_a_pause
    daily = counted(5, 1.day)
    pause 10
    [[TEN_PER_SECOND], [daily], [TEN_PER_SECOND, daily]].each do |limits|
      refused = book(*limits)
      refute refused.booked?
      assert_in_delta 10, refused.wait
    end
    assert_equal 0, book(name: "other").wait
    clock.pass 10
    assert_equal 0, book.wait
  end

  def test_a_short_pause_is_waited_for_and_emails_stay_spaced
    pause 2
    assert_waits [2, 2.1, 2.2], Array.new(3) { book.wait }
  end

  def test_a_pause_adds_to_a_longer_wait_of_the_limit_itself
    book(cost: 50, max_wait: nil)
    pause 2
    assert_in_delta 5, book(max_wait: 0).wait
  end

  def test_a_pause_can_get_longer_but_not_shorter
    pause 10
    pause 3
    assert_in_delta 10, book(max_wait: 0).wait
    clock.pass 5
    pause 10
    assert_in_delta 10, book(max_wait: 0).wait
    pause 0
    assert_in_delta 10, book(max_wait: 0).wait
  end

  def test_emails_that_never_wait_go_during_a_pause
    pause 10
    assert book(max_wait: nil).booked?
  end

  def test_places_come_after_the_pause_and_follow_each_other
    pause 10
    assert_waits [10, 10.1, 10.2], Array.new(3) { place }
    assert_waits [10, 10.1], Array.new(2) { place(line: :high) }
  end

  # Without room for the pause, all that do not fit would come back when it ends.
  def test_places_on_a_counted_limit_are_spread_after_a_long_pause
    limit = counted(2, 1)
    pause 100
    first, _, third, = places = Array.new(4) { place(limit) }
    assert_in_delta 100, first, 0.01
    assert_operator third, :>, 100.9, places.inspect
  end

  # Usage

  def test_usage_of_a_counted_limit
    limit = counted(10, 0.5)
    assert_equal [0], used(limit)
    book(limit, cost: 3)
    book(limit, cost: 4)
    assert_equal [7], used(limit)
    clock.pass 0.51
    assert_equal [0], used(limit)
  end

  def test_usage_of_a_spaced_limit_is_what_is_booked_ahead
    daily = counted(50, 1.day)
    assert_equal [0, 0], used(TEN_PER_SECOND, daily)
    book(TEN_PER_SECOND, daily, cost: 20)
    assert_equal [20, 20], used(TEN_PER_SECOND, daily)
  end

  def test_parallel_bookings_use_up_a_daily_limit_exactly
    fast = ActionMailerPacer::Limit.parse({ count: 1000, per: 1 })
    daily = counted(25, 1.day)
    booked = Array.new(8) { Thread.new { Array.new(5) { book(fast, daily).booked? } } }.flat_map(&:value)
    assert_equal 25, booked.count(true)
  end
end

# The same, but on the clock of the store itself. A slow machine only makes time
# pass, so each check must also hold when any step takes long.
module RealClockStoreTests
  include StoreHelpers

  def test_the_clock_runs_at_the_right_speed
    wait = nil
    time = elapsed do
      book(cost: 100)
      wait = book(max_wait: nil).wait
    end
    assert_includes (10 - time - 0.01)..10, wait
  end

  def test_the_wait_is_over_after_waiting
    book(cost: 5)
    sleep 0.51
    assert_equal 0, book.wait
  end

  def test_threads_that_wait_use_every_slot_once
    [TEN_PER_SECOND, counted(10, 1)].each_with_index do |limit, i|
      name = "name#{i}"
      wait = nil
      time = elapsed do
        Array.new(8) do
          Thread.new { 3.times { sleep book(limit, max_wait: 10, name: name).wait } }
        end.each(&:join)
        wait = book(limit, max_wait: nil, name: name).wait
      end
      # 24 emails came before this one, so it goes 2 seconds after the first.
      assert_operator time + wait, :>=, 2
    end
  end
end

class RedisStoreTest < PacerTest
  include StoreTests

  def setup
    super
    TestStores.use(:redis, clock: clock)
  end
end

class RedisStoreRealClockTest < PacerTest
  include RealClockStoreTests

  def setup
    super
    TestStores.use(:redis)
  end

  def redis = @redis ||= TestStores.redis_client

  def test_key_has_a_hash_tag_and_expires
    book
    assert_equal ["actionmailer_pacer:{ses}:spaced:1000"], redis.call("KEYS", "actionmailer_pacer:*")
    assert_includes 1..2000, redis.call("PTTL", "actionmailer_pacer:{ses}:spaced:1000")
  end

  def test_old_blocks_are_removed
    limit = counted(100, 0.5)
    4.times { book(limit); sleep 0.2 }
    key = "actionmailer_pacer:{ses}:counted:500"
    assert_operator redis.call("HLEN", key), :<=, 3
    assert_includes 1..1000, redis.call("PTTL", key)
  end

  def test_loads_the_script_again_after_redis_forgets_it
    book
    redis.call("SCRIPT", "FLUSH")
    assert book.booked?
  end

  def test_works_with_every_kind_of_client
    url = TestStores.redis_url
    clients = [
      Redis.new(url: url),
      ConnectionPool.new(size: 2) { Redis.new(url: url) },
      RedisClient.new(url: url, protocol: 2),
      RedisClient.config(url: url, protocol: 2).new_pool(size: 2),
      ConnectionPool.new(size: 2) { RedisClient.new(url: url, protocol: 2) }
    ]
    clients << RedisClient.new(url: url) if TestStores.redis_version >= Gem::Version.new("6")
    clients.each_with_index do |client, i|
      ActionMailerPacer.reset!
      TestStores.use(:redis, client: client)
      assert_equal 0, book(name: "client#{i}", cost: 50).wait
      assert_operator book(name: "client#{i}").wait, :>, 0
    end
  end
end

class DatabaseStoreTest < PacerTest
  include StoreTests

  def setup
    super
    TestStores.use(:database, clock: clock)
  end

  def test_booking_survives_a_rollback_of_the_apps_transaction
    ActiveRecord::Base.transaction do
      book(cost: 20)
      raise ActiveRecord::Rollback
    end
    assert_in_delta 2, book.wait
  end
end

class DatabaseStoreRealClockTest < PacerTest
  include RealClockStoreTests

  def setup
    super
    TestStores.use(:database)
  end

  def test_old_blocks_are_removed
    limit = counted(100, 0.5)
    4.times { book(limit); sleep 0.2 }
    assert_operator ActiveRecord::Base.connection.select_value("SELECT COUNT(*) FROM actionmailer_pacer_counters " \
                                                               "WHERE limit_key = 'counted:500:ses'"), :<=, 3
  end

  # With a time from before the wait, emails would look older than they are.
  def test_reads_the_time_after_getting_the_lock
    book # Creates the row for the lock.
    has_lock = Queue.new
    first = Thread.new do
      with_lock { |now| has_lock << true; sleep 0.3; now }
    end
    has_lock.pop
    second = with_lock { |now| now }
    assert_operator second - first.value, :>=, 290_000
  end

  def with_lock(&block)
    store = ActionMailerPacer.config.store
    store.send(:with_connection) { |connection| store.send(:with_lock, connection, store.send(:lock_key, "ses"), &block) }
  end

  # A process that hangs while it has the lock must not stop all email.
  def test_a_process_that_hangs_with_the_lock_does_not_hold_up_the_others
    book # Creates the row for the lock.
    has_lock, done = Queue.new, Queue.new
    holder = Thread.new do
      with_lock { |now| has_lock << true; done.pop; now }
    rescue ActiveRecord::StatementInvalid => e
      e
    end
    has_lock.pop

    result = nil
    time = elapsed { result = book(max_wait: nil) rescue $! }
    done << true
    if TestStores.postgresql? # Takes the lock away from the other process.
      assert_predicate result, :booked?
      assert_kind_of ActiveRecord::StatementInvalid, holder.value
    else
      assert_kind_of TestStores.sqlite? ? ActiveRecord::StatementInvalid : ActiveRecord::LockWaitTimeout, result
    end
    # SQLite's own timeout is also 5 seconds here, and the gem tries twice.
    assert_operator time, :<, TestStores.sqlite? ? 15 : 8
  ensure
    done << true
    holder.join
  end

  def test_counts_correctly_in_a_database_with_a_higher_isolation_level
    skip "only for PostgreSQL" unless TestStores.postgresql?

    book
    level = "SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL"
    ActionMailerPacer.config.store.send(:with_connection) do |connection|
      connection.execute("#{level} REPEATABLE READ")
      with_lock { |now| assert_equal "read committed", connection.select_value("SHOW transaction_isolation"); now }
    ensure
      connection.execute("#{level} READ COMMITTED")
    end
  end

  # Rails does this in the first booking of a process, to learn about the table.
  def test_sees_all_bookings_when_something_is_read_before_the_lock
    skip "SQLite cannot read before it takes the lock" if TestStores.sqlite?

    counter = ActionMailerPacer::DatabaseStore::Counter
    counter.define_singleton_method(:transaction) do |**options, &block|
      super(**options) { count && block.call }
    end
    daily = counted(25, 1.day)
    booked = Array.new(8) { Thread.new { Array.new(5) { book(daily).booked? } } }.flat_map(&:value)
    assert_equal 25, booked.count(true)
    assert_equal [25], used(daily)
  ensure
    counter&.singleton_class&.send(:remove_method, :transaction)
  end

  def test_works_inside_a_transaction_that_is_already_open
    book
    record = ActionMailerPacer::DatabaseStore::Record
    record.transaction { assert book(max_wait: nil).booked? }
  end

  def test_an_open_transaction_does_not_hold_up_other_senders
    ActiveRecord::Base.transaction do
      book
      assert Thread.new { book }.join(2), "another thread is stuck on the lock"
    end
  end

  def test_is_not_fooled_by_the_query_cache
    ActiveRecord::Base.cache do
      book
      sleep 0.3
      assert_equal 0, book.wait
    end
  end

  # Before Rails 8, waiting for SQLite's lock stopped every thread, also the one
  # that had the lock. Nothing moved until the wait timed out.
  def test_waiting_for_the_lock_does_not_stop_other_threads
    book
    store = ActionMailerPacer.config.store
    clock = store.send(:clock)
    store.define_singleton_method(:clock) { sleep(0.02) && clock } # While it has the lock.

    time = elapsed { Array.new(4) { Thread.new { 3.times { book(max_wait: nil) } } }.each(&:join) }
    assert_operator time, :<, 3
  end

  # Different names, whose rows are next to each other. Most bookings add a row
  # and delete an old one.
  def test_parallel_bookings_do_not_deadlock
    deadlocks = 0
    count = lambda do |*, payload|
      deadlocks += 1 if payload[:exception_object].is_a?(ActiveRecord::Deadlocked)
    end
    limit = counted(1000, 0.1)
    names = Array.new(4) { |i| "name#{i}" }
    names.each { |name| book(limit, name: name) } # Creates the rows for the locks.
    ActiveSupport::Notifications.subscribed(count, "sql.active_record") do
      Array.new(8) do |i|
        Thread.new { 100.times { |j| book(limit, name: names[(i + j) % 4]) } }
      end.each(&:join)
    end
    assert_equal 0, deadlocks
  end

  def test_works_while_the_app_reads_from_a_replica
    ActiveRecord::Base.while_preventing_writes { assert book.booked? }
  end
end

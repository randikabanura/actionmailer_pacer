# frozen_string_literal: true

require "test_helper"

# The two stores do the same arithmetic in different languages. This makes
# random bookings on a simulated clock, so days pass in seconds.
class StoreAgreementTest < PacerTest
  LIMITS = [
    { count: 5, per: 1.second },
    { count: 120, per: 1.minute, mode: :counted },
    { count: 1000, per: 1.day }
  ].map { |limit| ActionMailerPacer::Limit.parse(limit) }
  SPACED, *COUNTED = LIMITS

  def setup
    super
    TestStores.prepare_database
    @stores = [ActionMailerPacer::RedisStore.new(clock.redis), clock.stop(ActionMailerPacer::DatabaseStore.new(:primary))]
    @random = Random.new(Minitest.seed)
  end

  def test_both_stores_agree_and_never_exceed_a_limit
    sent = simulate(1500) { [0, 1, 5, 30].sample(random: @random) }

    COUNTED.each do |limit|
      busiest = sent.map { |time, _| sent.sum { |t, cost| t > time - limit.period_us && t <= time ? cost : 0 } }.max
      assert_operator busiest, :<=, limit.count
      assert_operator busiest, :>, limit.count * 0.9, "the test never came close to this limit"
    end
    sent.sort.each_cons(2) do |(time, cost), (next_time, _)|
      assert_operator next_time - time, :>=, cost * SPACED.period_us / SPACED.count
    end
  end

  # Far more emails at once than a day allows. Every one must get out, without
  # coming back much more often than needed.
  def test_a_large_backlog_gets_out_without_waking_up_too_often
    emails = 1000
    limits = [{ count: 5, per: 1.second }, { count: 100, per: 1.minute, mode: :counted }, { count: 300, per: 1.day }]
    limits.map! { |limit| ActionMailerPacer::Limit.parse(limit) }
    start = now = 1_800_000_000_000_000
    line = Array.new(emails) { |i| [now + i * 1000, i] }
    runs = Hash.new(0)
    sent = []

    until line.empty?
      time, email = line.shift
      now = [now, time].max
      runs[email] += 1
      redis, database = book(now, 1, 5, limits)
      assert_equal redis, database
      if redis.booked?
        sent << now + (redis.wait * 1_000_000).round
      else
        comes_back = [now + (redis.place * 1_000_000).round, email]
        line.insert(line.bsearch_index { |other| (other <=> comes_back) >= 0 } || line.size, comes_back)
      end
    end

    assert_equal emails, sent.size
    # 300 a day, so the last ones go on the fourth day.
    assert_includes 3.0..3.3, (sent.max - start) / 86_400_000_000.0
    assert_operator runs.values.sum, :<, emails * 4
    assert_operator runs.values.max, :<=, 8
  end

  def test_both_stores_agree_when_some_emails_skip_the_wait
    simulate(1500) { [0, 5, nil].sample(random: @random) }
  end

  # Kept out of the first test, where pauses could keep the traffic too far below
  # the limits to test them.
  def test_both_stores_agree_with_pauses
    simulate(1500, pauses: true) { [0, 1, 5, 30, nil].sample(random: @random) }
  end

  private

  def simulate(steps, pauses: false)
    now = 1_800_000_000_000_000
    sent = []
    steps.times do
      now += step_length
      pause(now, @random.rand(20.0)) if pauses && @random.rand < 0.05
      cost = @random.rand(1..4)
      max_wait = yield
      redis, database = book(now, cost, max_wait, longest_place: [nil, @random.rand(60.0), 10_000].sample(random: @random))
      assert_equal redis, database
      sent << [now + (redis.wait * 1_000_000).round, cost] if redis.booked?
    end
    sent
  end

  def pause(now, seconds)
    clock.now = now
    @stores.each { |store| store.pause("ses", seconds) }
  end

  # Mostly busy, with a quiet hour or so now and then.
  def step_length
    @random.rand < 0.02 ? @random.rand(10_000_000_000) : @random.rand(700_000)
  end

  def book(now, cost, max_wait, limits = LIMITS, longest_place: nil)
    clock.now = now
    options = { cost: cost, max_wait: max_wait, line: :normal, longest_place: longest_place }
    @stores.map { |store| store.book("ses", limits, **options) }
           .tap { assert_equal(*@stores.map { |store| store.used("ses", limits) }) }
  end
end

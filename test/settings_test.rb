# frozen_string_literal: true

require "test_helper"

class SettingsTest < PacerTest
  TEN_PER_SECOND = [{ count: 10, per: 1.second }].freeze

  # A name of its own for each, because mailers that share one must agree.
  def declare(name = "limit#{@names = @names.to_i + 1}", parent: ActionMailer::Base, limits: TEN_PER_SECOND, **options)
    Class.new(parent) { pace_deliveries(name, limits: limits, **options) }
  end

  def refute_allowed(message, &block)
    error = assert_raises(ActionMailerPacer::ConfigurationError, &block)
    assert_match message, error.message
  end

  def test_accepts_good_limits
    declare(limits: [{ count: 10, per: 1.second }])
    declare(limits: [{ count: 10, per: 60 }])
    declare(limits: -> { [{ count: 10, per: 1.second }] })
  end

  def test_rejects_bad_limits_when_the_class_loads
    refute_allowed(/count/) { declare(limits: [{ count: 0, per: 1.second }]) }
    refute_allowed(/count/) { declare(limits: [{ count: -1, per: 1.second }]) }
    refute_allowed(/count/) { declare(limits: [{ count: "10", per: 1.second }]) }
    refute_allowed(/count/) { declare(limits: [{ per: 1.second }]) }
    refute_allowed(/per/) { declare(limits: [{ count: 10 }]) }
    refute_allowed(/per/) { declare(limits: [{ count: 10, per: 0 }]) }
    refute_allowed(/burst/) { declare(limits: [{ count: 10, per: 1, burst: 3 }]) }
    refute_allowed(/limits/) { declare(limits: []) }
    refute_allowed(/limits/) { declare(limits: nil) }
    refute_allowed(/count/) { declare(limits: -> { [{ count: 0, per: 1.second }] }) }
  end

  def test_accepts_several_limits
    declare(limits: [{ count: 12, per: 1.second }, { count: 50_000, per: 1.day }])
    declare(limits: [{ count: 12, per: 1.minute }, { count: 5, per: 1.minute, mode: :counted }])
  end

  def test_the_mode_follows_the_time_frame_unless_given
    modes = [{ per: 60 }, { per: 61 }, { per: 60, mode: :counted }, { per: 61, mode: :spaced }].map do |options|
      ActionMailerPacer::Limit.parse({ count: 1, **options }).mode
    end
    assert_equal %i[spaced counted counted spaced], modes
  end

  def test_the_default_mode_can_be_configured
    modes = lambda do |longest|
      ActionMailerPacer.config.spaced_up_to = longest
      [1.second, 1.hour, 1.day].map { |per| ActionMailerPacer::Limit.parse({ count: 1, per: per }).mode }
    end
    assert_equal %i[counted counted counted], modes.call(0)
    assert_equal %i[spaced counted counted], modes.call(1)
    assert_equal %i[spaced spaced counted], modes.call(1.hour)
    assert_equal :counted, ActionMailerPacer::Limit.parse({ count: 1, per: 1, mode: :counted }).mode
  end

  def test_a_mailer_follows_the_configured_default_mode
    ActionMailerPacer.config.spaced_up_to = 0
    TestStores.use(:redis)
    declare(:bursts, limits: [{ count: 10, per: 1.second, reserve: 2 }]) # Only counted limits have a reserve.
    assert_equal [:counted], ActionMailerPacer.usage(:bursts).map(&:mode)
  end

  def test_rejects_limits_that_would_share_a_count
    refute_allowed(/same/) { declare(limits: [{ count: 1, per: 1.day }, { count: 2, per: 24.hours }]) }
  end

  def test_rejects_an_unknown_mode
    refute_allowed(/mode/) { declare(limits: [{ count: 1, per: 1, mode: :fast }]) }
  end

  def test_accepts_a_reserve_on_a_counted_limit
    declare(limits: [{ count: 10, per: 1.day, reserve: 2 }])
    declare(limits: [{ count: 10, per: 1.day, reserve: 0 }])
  end

  def test_rejects_a_bad_reserve
    refute_allowed(/spaced/) { declare(limits: [{ count: 10, per: 1, reserve: 2 }]) }
    refute_allowed(/reserve/) { declare(limits: [{ count: 10, per: 1.day, reserve: 10 }]) }
    refute_allowed(/reserve/) { declare(limits: [{ count: 10, per: 1.day, reserve: -1 }]) }
    refute_allowed(/reserve/) { declare(limits: [{ count: 10, per: 1.day, reserve: 1.5 }]) }
  end

  def test_rejects_an_unknown_priority
    refute_allowed(/priority/) { Class.new(ActionMailer::Base) { pace_priority :urgent } }
  end

  def test_rejects_bad_options
    refute_allowed(/name/) { declare("") }
    refute_allowed(/name/) { declare("a{b}") }
    refute_allowed(/count_by/) { declare(count_by: :domain) }
    refute_allowed(/on_limit/) { declare(on_limit: :ignore) }
    refute_allowed(/max_wait/) { declare(max_wait: -1) }
    refute_allowed(/throttled_by/) { declare(throttled_by: IOError) }
  end

  def test_rejects_different_limits_under_one_name
    declare(:ses)
    message = /anonymous mailer and an anonymous mailer both use pace_deliveries "ses"/
    refute_allowed(message) { declare(:ses, limits: [{ count: 11, per: 1.second }]) }
    refute_allowed(message) { declare("ses", limits: [*TEN_PER_SECOND, { count: 100, per: 1.day }]) }
    refute_allowed(message) { declare(:ses, parent: declare, limits: [{ count: 10, per: 2.seconds }]) }
  end

  def test_a_rejected_mailer_does_not_change_the_usage
    TestStores.use(:redis)
    declare(:ses)
    refute_allowed(/different limits/) { declare(:ses, limits: [{ count: 11, per: 1.second }]) }
    assert_equal [10], ActionMailerPacer.usage(:ses).map(&:count)
  end

  def test_accepts_the_same_limits_under_one_name
    day = { count: 100, per: 1.day, reserve: 10 }
    declare(:ses, limits: [*TEN_PER_SECOND, day])
    declare(:ses, limits: [{ **day, per: 24.hours, mode: :counted }, *TEN_PER_SECOND], count_by: :message)
    refute_allowed(/different/) { declare(:ses, limits: [*TEN_PER_SECOND, { **day, reserve: 11 }]) }
  end

  # Their numbers can change at any time, so there is nothing to compare.
  def test_does_not_compare_limits_from_a_lambda
    declare(:ses)
    declare(:ses, limits: -> { [{ count: 11, per: 1.second }] })
    declare(:ses)
  end

  def test_accepts_new_limits_after_a_reload
    declare(:ses)
    ActionMailerPacer.forget_declared_limits
    declare(:ses, limits: [{ count: 11, per: 1.second }])
  end

  def test_rejects_a_second_pace_deliveries_in_one_mailer
    refute_allowed(/twice/) do
      Class.new(ActionMailer::Base) do
        pace_deliveries :second, limits: TEN_PER_SECOND
        pace_deliveries :day, limits: [{ count: 100, per: 1.day }]
      end
    end
  end

  def test_a_subclass_can_replace_the_limits
    child = declare(:child, parent: declare(:parent))
    assert_equal "child", child._delivery_pacing.name
    assert_equal "child", Class.new(child)._delivery_pacing.name
  end

  def test_rejects_a_bad_expiry
    [0, -1, "10", :day].each do |time|
      refute_allowed(/pace_expiry/) { Class.new(ActionMailer::Base) { pace_expiry time } }
    end
  end

  def test_rejects_bad_configuration
    refute_allowed(/on_limit/) { ActionMailerPacer.configure { |c| c.on_limit = :ignore } }
    refute_allowed(/on_store_error/) { ActionMailerPacer.configure { |c| c.on_store_error = :ignore } }
    refute_allowed(/outside_jobs/) { ActionMailerPacer.configure { |c| c.outside_jobs = :ignore } }
    refute_allowed(/max_wait/) { ActionMailerPacer.configure { |c| c.max_wait = nil } }
    refute_allowed(/spaced_up_to/) { ActionMailerPacer.configure { |c| c.spaced_up_to = -1 } }
    refute_allowed(/spaced_up_to/) { ActionMailerPacer.configure { |c| c.spaced_up_to = :day } }
    refute_allowed(/throttled_by/) { ActionMailerPacer.configure { |c| c.throttled_by = true } }
    refute_allowed(/both/) do
      ActionMailerPacer.configure do |c|
        c.redis = Object.new
        c.database = :primary
      end
    end
  end
end

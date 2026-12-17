# frozen_string_literal: true

require "test_helper"

class SettingsTest < PacerTest
  def declare(name = :ses, limits: [{ count: 10, per: 1.second }], **options)
    Class.new(ActionMailer::Base) { pace_deliveries(name, limits: limits, **options) }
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
  end

  def test_rejects_bad_configuration
    refute_allowed(/on_limit/) { ActionMailerPacer.configure { |c| c.on_limit = :ignore } }
    refute_allowed(/on_store_error/) { ActionMailerPacer.configure { |c| c.on_store_error = :ignore } }
    refute_allowed(/outside_jobs/) { ActionMailerPacer.configure { |c| c.outside_jobs = :ignore } }
    refute_allowed(/max_wait/) { ActionMailerPacer.configure { |c| c.max_wait = nil } }
    refute_allowed(/spaced_up_to/) { ActionMailerPacer.configure { |c| c.spaced_up_to = -1 } }
    refute_allowed(/spaced_up_to/) { ActionMailerPacer.configure { |c| c.spaced_up_to = :day } }
    refute_allowed(/both/) do
      ActionMailerPacer.configure do |c|
        c.redis = Object.new
        c.database = :primary
      end
    end
  end
end

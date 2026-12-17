# frozen_string_literal: true

require "active_support/duration"

module ActionMailerPacer
  # A number of emails in a time frame, given in seconds.
  #
  # [:spaced]  emails are spread evenly over the time frame
  # [:counted] emails go at any speed until the count is used up
  #
  # The +reserve+ is the part of +count+ that only high-priority mail can use.
  Limit = Data.define(:count, :period, :mode, :reserve) do
    # Builds a limit from what +pace_deliveries+ accepts, such as
    # <tt>{ count: 12, per: 1.second }</tt>.
    def self.parse(options)
      raise ConfigurationError, "each of limits must be a hash, not #{options.inspect}" unless options.is_a?(Hash)

      count, per = options.values_at(:count, :per)
      unknown = options.keys - %i[count per mode reserve]

      raise ConfigurationError, "unknown limit settings: #{unknown.join(", ")}" if unknown.any?
      unless count.is_a?(Integer) && count.positive?
        raise ConfigurationError, "count must be a whole number above 0, not #{count.inspect}"
      end
      unless Settings.number?(per) && per.to_f >= 0.001
        raise ConfigurationError, "per must be a time frame, such as 1.second, not #{per.inspect}"
      end
      mode = options.fetch(:mode) { per.to_f <= ActionMailerPacer.config.spaced_up_to ? :spaced : :counted }
      mode = Settings.one_of(:mode, mode, Settings::MODES)
      new(count: count, period: per.to_f, mode: mode, reserve: check_reserve(options.fetch(:reserve, 0), count, mode))
    end

    def self.check_reserve(reserve, count, mode)
      unless reserve.is_a?(Integer) && reserve >= 0 && reserve < count
        raise ConfigurationError, "reserve must be a whole number below count, not #{reserve.inspect}"
      end
      if reserve.positive? && mode == :spaced
        raise ConfigurationError, "reserve is only for counted limits, and this one is spaced"
      end

      reserve
    end
    private_class_method :check_reserve

    # The limit as mail of this priority sees it.
    def for_priority(priority) = priority == :high ? self : with(count: count - reserve, reserve: 0)

    def counted? = mode == :counted

    # Names the count in the store. Changing the number of emails keeps the count,
    # changing the time frame starts a new one.
    def key = "#{mode}:#{period_ms}"

    def period_ms = (period * 1000).round

    # The stores count in microseconds.
    def period_us = period_ms * 1000

    # Counted limits add up emails in blocks of this length.
    def block_us = period_us.ceildiv(288)
  end
end

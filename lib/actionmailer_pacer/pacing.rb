# frozen_string_literal: true

module ActionMailerPacer
  # The settings of one +pace_deliveries+ call.
  class Pacing # :nodoc:
    attr_reader :name, :count_by

    def initialize(name, limits:, count_by: :recipient, max_wait: nil, on_limit: nil, throttled_by: nil, if: nil)
      @name = check_name(name)
      @limits = limits
      @count_by = Settings.one_of(:count_by, count_by, %i[recipient message])
      @max_wait = Settings.seconds(:max_wait, max_wait) unless max_wait.nil?
      @on_limit = Settings.one_of(:on_limit, on_limit, Settings::ON_LIMIT) unless on_limit.nil?
      @throttled_by = Settings.callable(:throttled_by, throttled_by)
      @condition = binding.local_variable_get(:if)
      @fixed_limits = read_limits
    end

    # A lambda is called again for each email, so its numbers can change.
    def limits = @limits.respond_to?(:call) ? read_limits : @fixed_limits

    # Nil when the limits come from a lambda.
    def fixed_limits = (@fixed_limits unless @limits.respond_to?(:call))

    def max_wait = @max_wait || ActionMailerPacer.config.max_wait
    def on_limit = @on_limit || ActionMailerPacer.config.on_limit
    def throttled_by = @throttled_by || ActionMailerPacer.config.throttled_by

    def applies_to?(mailer)
      case @condition
      when nil then true
      when Symbol, String then mailer.send(@condition)
      else mailer.instance_exec(&@condition)
      end
    end

    private

    # Braces would break the Redis Cluster hash tag.
    def check_name(name)
      return name.to_s if name.to_s.match?(/\A[^{}\s]{1,100}\z/)

      raise ConfigurationError, "the limit's name must be 1 to 100 characters without spaces or braces, " \
                                "not #{name.inspect}"
    end

    def read_limits
      limits = @limits.respond_to?(:call) ? @limits.call : @limits
      unless limits.is_a?(Array) && limits.any?
        raise ConfigurationError, "limits must be a list such as [{ count: 12, per: 1.second }]"
      end

      limits = limits.map { |limit| Limit.parse(limit) }
      if limits.uniq(&:key).size < limits.size
        raise ConfigurationError, "two limits have the same mode and time frame; keep the lower one"
      end

      limits
    end
  end
end

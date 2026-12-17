# frozen_string_literal: true

module ActionMailerPacer
  class Error < StandardError; end

  # A setting is wrong.
  class ConfigurationError < Error; end

  # The store could not be used. Only raised with +on_store_error: :raise+.
  # The original error is the +cause+.
  class StoreError < Error; end

  # The email has more recipients than a limit allows in its whole time frame, so
  # waiting would never help.
  class EmailTooLarge < Error
    def initialize(limit_name, recipients, limit)
      super("An email to #{recipients} recipients can never fit the #{limit_name} sending limit of " \
            "#{limit.count} per #{limit.period.round} seconds")
    end
  end

  # There is no room for the email within +max_wait+.
  class LimitReached < Error
    attr_reader :limit_name, :retry_in, :retry_at

    def initialize(limit_name, retry_in)
      @limit_name = limit_name
      @retry_in = retry_in
      @retry_at = Time.now + retry_in
      super("The #{limit_name} sending limit has no room for another #{retry_in.round(1)} seconds")
    end
  end
end

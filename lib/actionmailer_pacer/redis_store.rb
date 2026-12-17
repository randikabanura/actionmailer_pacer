# frozen_string_literal: true

require "digest/sha1"

module ActionMailerPacer
  # Keeps the counts in Redis. The arithmetic is in the Lua scripts, which Redis
  # runs as one atomic step each.
  class RedisStore # :nodoc:
    Script = Data.define(:source, :sha) do
      def self.read(name)
        source = File.read(File.join(__dir__, name)).freeze
        new(source: source, sha: Digest::SHA1.hexdigest(source).freeze)
      end
    end

    BOOK = Script.read("book.lua")
    USAGE = Script.read("usage.lua")
    PAUSE = Script.read("pause.lua")

    def initialize(client)
      @client = client
    end

    def check!(_environment) = nil

    # A refused email joins the +line+, +:normal+ or +:high+, if there is one. Not
    # when its place would be later than +longest_place+.
    def book(name, limits, cost:, max_wait:, line: nil, longest_place: nil)
      keys = [pause_key(name)] + keys(name, limits) + keys(name, limits, prefix: "line:#{line || :normal}:")
      arguments = [cost, microseconds(max_wait), line ? 1 : 0, microseconds(longest_place)]
      booked, wait, place = run(BOOK, keys, arguments + limit_arguments(limits))

      Booking.from_us(booked: booked == 1, wait: wait, place: (place unless place.negative?))
    end

    # Leaves no room on any limit of this name for a number of seconds.
    def pause(name, seconds)
      run(PAUSE, [pause_key(name)], [microseconds(seconds)])
    end

    # Returns the number of emails used for each limit.
    def used(name, limits) = run(USAGE, keys(name, limits), limit_arguments(limits))

    private

    # The braces keep all keys of a name on the same Redis Cluster server.
    def keys(name, limits, prefix: "")
      limits.map { |limit| "actionmailer_pacer:{#{name}}:#{prefix}#{limit.key}" }
    end

    def pause_key(name) = "actionmailer_pacer:{#{name}}:pause"

    def microseconds(seconds) = seconds ? (seconds * 1_000_000).round : -1

    def limit_arguments(limits)
      limits.flat_map { |limit| [limit.mode.to_s, limit.count, limit.period_us, limit.block_us] }
    end

    def run(script, keys, arguments)
      with_client do |client|
        client.call("EVALSHA", script.sha, keys.size, *keys, *arguments)
      rescue StandardError => e
        raise unless e.message.start_with?("NOSCRIPT")

        client.call("EVAL", script.source, keys.size, *keys, *arguments)
      end
    end

    def with_client(&block)
      @client.respond_to?(:with) ? @client.with(&block) : yield(@client)
    end
  end
end

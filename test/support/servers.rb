# frozen_string_literal: true

require "fileutils"
require "socket"
require "tmpdir"

# Starts throwaway servers for the tests, so they never touch a server that is
# already running on this machine.
module Servers
  def self.free_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  class Redis
    attr_reader :url, :port

    def initialize(*options, port: Servers.free_port)
      @port = port
      @dir = Dir.mktmpdir
      @url = "redis://127.0.0.1:#{port}/0"
      @owner = Process.pid
      @pid = spawn("redis-server", "--port", port.to_s, "--bind", "127.0.0.1", "--save", "", "--dir", @dir, *options,
                   out: File::NULL, err: File::NULL)
      wait_until_up(port)
    end

    def stop
      return if @pid.nil? || Process.pid != @owner

      Process.kill(:TERM, @pid)
      Process.wait(@pid)
      @pid = nil
      FileUtils.remove_entry(@dir)
    end

    private

    def wait_until_up(port)
      100.times do
        return TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
      end
      raise "redis-server did not start"
    end
  end

  # Three servers that each hold a third of the keys.
  class RedisCluster
    SLOTS = 16_384

    def self.version = Gem::Version.new(`redis-server --version`[/v=(\S+)/, 1])
    def self.supported? = version >= Gem::Version.new("7")

    def initialize
      # A server also listens on its port plus 10000, which must be a valid port.
      @servers = Array.new(3) do
        port = Servers.free_port
        port = Servers.free_port until port < 55_000
        Redis.new("--cluster-enabled", "yes", *open_bus, port: port)
      end
      join
    end

    def urls = @servers.map { |server| server.url.delete_suffix("/0") }
    def stop = @servers.each(&:stop)

    private

    # Newer versions of Redis refuse to start with a cluster port that has no
    # password. These servers can only be reached from this machine.
    def open_bus
      self.class.version >= Gem::Version.new("8.12") ? ["--cluster-bus-port-protected-mode", "no"] : []
    end

    def join
      clients = @servers.map { |server| RedisClient.new(url: server.url, protocol: 2) }
      clients.each_with_index do |client, i|
        client.call("CLUSTER", "ADDSLOTSRANGE", i * SLOTS / 3, ((i + 1) * SLOTS / 3) - 1)
        client.call("CLUSTER", "SET-CONFIG-EPOCH", i + 1)
      end
      @servers.drop(1).each { |server| clients.first.call("CLUSTER", "MEET", "127.0.0.1", server.port) }
      200.times do
        return if clients.all? { |client| client.call("CLUSTER", "INFO").include?("cluster_state:ok") }

        sleep 0.05
      end
      raise "the Redis cluster did not start"
    ensure
      clients&.each(&:close)
    end
  end
end

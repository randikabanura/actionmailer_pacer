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
    attr_reader :url

    def initialize
      port = Servers.free_port
      @dir = Dir.mktmpdir
      @url = "redis://127.0.0.1:#{port}/0"
      @owner = Process.pid
      @pid = spawn("redis-server", "--port", port.to_s, "--bind", "127.0.0.1", "--save", "", "--dir", @dir,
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
end

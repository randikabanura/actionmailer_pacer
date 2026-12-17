# frozen_string_literal: true

require "socket"

# A small SMTP server that, like a real provider, refuses emails above a number
# per rolling second. Records when each email arrived and to whom.
class FakeSmtpServer
  attr_reader :port, :accepted, :refused

  def initialize(limit: nil)
    @limit = limit
    @accepted = []
    @refused = []
    @mutex = Mutex.new
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @thread = Thread.new { loop { Thread.new(@server.accept) { |client| serve(client) } } }
  end

  def stop
    @thread.kill
    @server.close
  end

  private

  def serve(client)
    recipient = nil
    client.write "220 fake\r\n"
    while (line = client.gets)
      case line
      when /\ARCPT TO:<(.+?)>/i
        recipient = Regexp.last_match(1)
        client.write "250 ok\r\n"
      when /\ADATA/i
        client.write "354 go\r\n"
        nil until client.gets == ".\r\n"
        client.write(receive(recipient) ? "250 ok\r\n" : "454 Maximum sending rate exceeded\r\n")
      when /\AQUIT/i
        client.write "221 bye\r\n"
        break
      else
        client.write "250 ok\r\n"
      end
    end
  rescue Errno::ECONNRESET, Errno::EPIPE
    nil
  ensure
    client.close
  end

  def receive(recipient)
    @mutex.synchronize do
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      full = @limit && @accepted.count { |time, _| time > now - 1 } >= @limit
      (full ? @refused : @accepted) << [now, recipient]
      !full
    end
  end
end

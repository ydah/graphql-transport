# frozen_string_literal: true

require "socket"

# Passes connections on to a server until #silence, after which the open ones stay open but carry nothing, as when a
# host disappears from the network. New connections work.
class SilentProxy
  attr_reader :port

  def initialize(host, port)
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @generation = 0
    @accepting = Thread.new do
      loop do
        client = @server.accept
        server = TCPSocket.new(host, port)
        [[client, server], [server, client]].each { |from, to| pass(from, to, @generation) }
      end
    end
  end

  def silence = @generation += 1

  def close
    @accepting.kill
    @server.close
  end

  private

  def pass(from, to, generation)
    Thread.new do
      loop do
        data = from.readpartial(65_536)
        to.write(data) if generation == @generation
      end
    rescue IOError, SystemCallError
      to.close
    end
  end
end

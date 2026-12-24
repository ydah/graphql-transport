# frozen_string_literal: true

require_relative "../../spec/support/fake_socket"

class WebSocketScenario < Scenario
  # A client whose network is slow at times and may vanish.
  class Socket < FakeSocket
    attr_reader :received

    def initialize(random)
      super()
      @random = random
      @received = []
    end

    def write(text)
      raise Errno::EPIPE if @gone

      sleep(@random.rand * 0.002) if @random.rand < 0.2
      @received << JSON.parse(text)
    end

    def send_close(code, reason)
      raise IOError, "closed" if @gone

      @received << { "close" => [code, reason] }
      @inbound.close
    end

    def send_json(message)
      super unless closed?
    end

    def vanish
      @gone = true
      disconnect
    end
  end

  private

  def start
    config = GraphQL::Transport::WebSocket::Config.new(**options, keepalive: 0.02, pong_timeout: 5)
    @sockets = Array.new(3) { Socket.new(@random) }
    @sessions = @sockets.map do |socket|
      @task.async { GraphQL::Transport::WebSocket::Session.new(socket, nil, config).run }
    end
    @sockets.each { |socket| socket.send_json(type: "connection_init") }
    eventually("no connection_ack") { @sockets.all? { |socket| socket.received.any? } }
  end

  # Four ids, so that a client uses the id of an operation that is ending again.
  def step
    socket = pick(@sockets)
    id = @random.rand(4).to_s
    case @random.rand(12)
    when 0..4 then socket.send_json(id: id, type: "subscribe", payload: { query: pick(QUERIES) })
    when 5..7 then socket.send_json(id: id, type: "complete")
    when 8..10 then trigger
    when 11 then pick([socket.method(:vanish), socket.method(:disconnect), -> {}, -> {}]).call
    end
  end

  def finish
    @sockets.each(&:disconnect)
    eventually("a session is still running") { @sessions.all?(&:finished?) }
    @sockets.each { |socket| check(socket.received) }
  end

  def check(received)
    closed_at = received.index { |message| message.key?("close") } or return
    @problems << "a message after the close frame" unless closed_at == received.size - 1
    @problems << "closed with 4500" if received[closed_at]["close"].first == 4500
  end
end

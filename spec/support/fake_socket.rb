# frozen_string_literal: true

require "json"

# Stands in for an Async::WebSocket connection: the spec plays the client side.
class FakeSocket
  attr_reader :dropped_with

  def initialize
    @inbound = Thread::Queue.new
    @outbound = Thread::Queue.new
  end

  def protocol = GraphQL::Transport::WebSocket::PROTOCOL

  def send_json(message) = @inbound << Protocol::WebSocket::TextMessage.new(JSON.generate(message))
  def send_frame(frame) = @inbound << frame
  def disconnect = @inbound.close

  # The next message the server wrote, or {"close" => [code, reason]} for its close frame.
  def receive(timeout: 2)
    @outbound.pop(timeout: timeout) or raise "nothing received within #{timeout}s"
  end

  def silent?(timeout: 0.3) = @outbound.pop(timeout: timeout).nil?

  def read = @inbound.pop
  def write(text) = @outbound << JSON.parse(text)
  def flush = nil
  def drain = nil

  def send_close(code, reason) = @outbound << { "close" => [code, reason] }

  # The server dropped the connection; reads end as if the client hung up.
  def close(code = 1000, reason = "")
    @dropped_with = [code, reason]
    @inbound.close
  end

  def closed? = @inbound.closed?
end

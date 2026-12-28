# frozen_string_literal: true

require "protocol/http1"
require "stringio"

RSpec.describe GraphQL::Transport::WebSocket::Connection do
  def connection(*frames, max_message_bytes: 200)
    io = StringIO.new("".b)
    client = Protocol::WebSocket::Framer.new(io)
    frames.each { |frame| client.write_frame(frame) }
    io.rewind
    described_class.new(io, "graphql-transport-ws", max_message_bytes: max_message_bytes)
  end

  def text(size, finished: true) = Protocol::WebSocket::TextFrame.new(finished, "x" * size)
  def close(code, reason) = Protocol::WebSocket::CloseFrame.new.tap { |frame| frame.pack(code, reason) }
  def continuation(size, finished: true) = Protocol::WebSocket::ContinuationFrame.new(finished, "x" * size)

  it "reads a message of exactly max_message_bytes, whole or fragmented" do
    socket = connection(text(200), text(150, finished: false), continuation(50), text(199, finished: false),
                        continuation(0))
    expect(Array.new(3) { socket.read.buffer.bytesize }).to eq([200, 200, 199])
  end

  it "takes the control frames between the fragments of a message, however large, into no account" do
    ping = Protocol::WebSocket::PingFrame.new(true, "x" * 125)
    sockets = [1000, 1001].map do |code|
      socket = connection(text(100, finished: false), ping, continuation(0), text(100, finished: false),
                          close(code, "bye"), max_message_bytes: 101)
      socket.define_singleton_method(:receive_ping) { |_ping| nil } # the pong would go where the next frame is read
      expect(socket.read.buffer.bytesize).to eq(100)
      socket
    end
    expect(sockets.first.read).to be_nil
    expect { sockets.last.read }.to raise_error(Protocol::WebSocket::ClosedError, "bye")
  end

  it "refuses a larger message without reading it into memory, and still reads what follows" do
    socket = connection(text(100_000), text(5))
    expect { socket.read }.to raise_error(GraphQL::Transport::WebSocket::Message::Invalid, "Message exceeds 200 bytes")
    expect(socket.read.buffer).to eq("xxxxx")
  end

  # A control frame has at most 125 bytes. The framer would notice that this one continues nothing.
  it "refuses a frame larger than a control frame and the limit before it reads what the frame is" do
    expect { connection(continuation(126), max_message_bytes: 100).read }
      .to raise_error(GraphQL::Transport::WebSocket::Message::Invalid, "Message exceeds 100 bytes")
  end

  it "refuses fragments that add up to a larger message, and still reads what follows" do
    socket = connection(text(150, finished: false), continuation(51), text(5))
    expect { socket.read }.to raise_error(GraphQL::Transport::WebSocket::Message::Invalid)
    expect(socket.read.buffer).to eq("xxxxx")
  end

  it "takes a connection that ends within a frame, or was closed meanwhile, for a disconnect" do
    masked = Protocol::WebSocket::TextFrame.new(true, "x" * 200, mask: "mask")
    bytes = StringIO.new("".b).tap { |io| Protocol::WebSocket::Framer.new(io).write_frame(masked) }.string
    [1, 3, 7, 50].each do |size|
      socket = described_class.new(StringIO.new(bytes[0, size]), "graphql-transport-ws", max_message_bytes: 200)
      expect { socket.read }.to raise_error(EOFError)
    end
    closed = Protocol::HTTP1::Connection.new(nil, state: :open)
    stream = Protocol::HTTP::Body::Stream.new(Protocol::HTTP1::Body::Remainder.new(closed))
    socket = described_class.new(stream, "graphql-transport-ws", max_message_bytes: 200)
    expect { socket.read }.to raise_error(EOFError)
  end

  it "passes on any other mistake of the code below it" do
    [-> { nil.upcase }, -> { "".readpartial(1) }].each do |mistake|
      stream = double(close: nil, flush: nil, write: nil)
      allow(stream).to receive(:read) { mistake.call }
      socket = described_class.new(stream, "graphql-transport-ws", max_message_bytes: 200)
      expect { socket.read }.to raise_error(NoMethodError)
    end
  end

  it "waits until the network took what was written, or is gone", :async do
    network = Class.new do
      attr_reader :asked

      def initialize(closed: false)
        @closed = closed
        @asked = 0
      end

      def output = self
      def ready? = (@asked += 1) && !@taken
      def closed? = @closed
      def take = @taken = true
    end
    drained = lambda do |stream|
      Async { described_class.new(stream, "graphql-transport-ws", max_message_bytes: 200).drain }
    end

    slow = network.new
    draining = drained.call(slow)
    sleep 0.03
    expect(draining).to be_running
    slow.take
    draining.wait

    fast = network.new
    draining = drained.call(fast)
    fast.take
    draining.wait
    expect(fast.asked).to eq(1)

    drained.call(network.new(closed: true)).wait
  end

  it "refuses an endless run of empty fragments" do
    socket = connection(text(0, finished: false), *Array.new(200) { continuation(0, finished: false) })
    expect { socket.read }.to raise_error(GraphQL::Transport::WebSocket::Message::Invalid)
  end
end

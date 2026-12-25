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
  def continuation(size, finished: true) = Protocol::WebSocket::ContinuationFrame.new(finished, "x" * size)

  it "reads a message of exactly max_message_bytes, whole or fragmented" do
    socket = connection(text(200), text(150, finished: false), continuation(50))
    expect([socket.read, socket.read].map { |message| message.buffer.bytesize }).to eq([200, 200])
  end

  it "refuses a larger message without reading it into memory, and still reads what follows" do
    socket = connection(text(100_000), text(5))
    expect { socket.read }.to raise_error(GraphQL::Transport::WebSocket::Message::Invalid, "Message exceeds 200 bytes")
    expect(socket.read.buffer).to eq("xxxxx")
  end

  it "refuses fragments that add up to a larger message" do
    socket = connection(text(150, finished: false), continuation(51, finished: false))
    expect { socket.read }.to raise_error(GraphQL::Transport::WebSocket::Message::Invalid)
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

  it "refuses an endless run of empty fragments" do
    socket = connection(text(0, finished: false), *Array.new(200) { continuation(0, finished: false) })
    expect { socket.read }.to raise_error(GraphQL::Transport::WebSocket::Message::Invalid)
  end
end

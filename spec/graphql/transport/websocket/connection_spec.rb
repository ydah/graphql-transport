# frozen_string_literal: true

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

  it "refuses an endless run of empty fragments" do
    socket = connection(text(0, finished: false), *Array.new(200) { continuation(0, finished: false) })
    expect { socket.read }.to raise_error(GraphQL::Transport::WebSocket::Message::Invalid)
  end
end

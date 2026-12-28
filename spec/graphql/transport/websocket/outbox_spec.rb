# frozen_string_literal: true

RSpec.describe GraphQL::Transport::WebSocket::Outbox, :async do
  let(:network) do
    Class.new do
      attr_reader :writes

      def initialize = @writes = []
      def write(data) = @writes << data.dup
      def flush = nil

      # A client's ping.
      def read(size) = (@incoming ||= StringIO.new("\x89\x02hi".b)).read(size)
      def close = nil
    end.new
  end
  let(:socket) { GraphQL::Transport::WebSocket::Connection.new(network, "graphql-transport-ws", max_message_bytes: 100) }
  let(:outbox) { described_class.new(socket, max: 100) }

  # The unmasked frames of what was written at once, as [opcode, payload].
  def frames(data)
    io = StringIO.new(data)
    result = []
    until io.eof?
      first, length = io.read(2).unpack("CC")
      length = io.read(2).unpack1("n") if length == 126
      result << [first & 0x0f, io.read(length)]
    end
    result
  end

  def run(*messages)
    messages.each { |message| outbox.push(message) }
    task = Async { outbox.run(write_timeout: 1) { 1 } }
    yield if block_given?
    outbox.close(1000, "done")
    task.wait
    network.writes.map { |data| frames(data) }
  end

  it "writes a frame and the messages queued with it at once" do
    expect(run("one", "zwei – drei", "x" * 200)).to eq(
      [[[1, "one"], [1, (+"zwei – drei").b], [1, "x" * 200]], [[8, (+"\x03\xE8done").b]]]
    )
  end

  # A batch ends with the message that fills its 16 KiB.
  { 5000 => [4, 4, 1], 4096 => [4, 4, 1], 5461 => [4, 4, 1] }.each do |bytes, sizes|
    it "writes no more than a batch at once when messages have #{bytes} bytes" do
      expect(run(*Array.new(8) { "x" * bytes }).map(&:size)).to eq(sizes)
    end
  end

  it "writes only the close frame when the connection is closed with messages waiting" do
    outbox.push("late")
    outbox.close(1000, "done")
    Async { outbox.run { nil } }.wait
    expect(network.writes.map { |data| frames(data) }).to eq([[[8, (+"\x03\xE8done").b]]])
  end

  it "writes the pong for a ping without waiting for a message" do
    socket.read_frame
    expect(network.writes.map { |data| frames(data) }).to eq([[[10, "hi"]]])
  end
end

# frozen_string_literal: true

require "graphql/transport/broker/remote"

# What the brokers with a server share, with a server that does what the example says.
RSpec.describe GraphQL::Transport::Broker::Remote, :async do
  # Each connection takes one of the given: an error instead of the connection, or the events until it is lost. Those
  # after them stay open.
  let(:remote) do
    Class.new(described_class) do
      attr_reader :log

      def initialize(*connections)
        super()
        @connections = connections
        @log = []
      end

      private

      def connect
        @log << :connect
        @events = @connections.shift
        raise @events if @events.is_a?(String)
      end

      def disconnect = @log << :disconnect

      def receive
        return Thread::Queue.new.pop unless @events

        @events.shift or raise "connection lost"
      end
    end
  end
  let(:events) { [] }
  let(:waits) { [] }

  def broker(*connections)
    (@broker = remote.new(*connections)).tap { |broker| allow(broker).to receive(:sleep) { |wait| waits << wait } }
  end

  around do |example|
    callback = ->(*, payload) { events << payload[:event] }
    ActiveSupport::Notifications.subscribed(callback, "broker.graphql_transport") { example.run }
  end

  after { @broker&.close }

  it "waits twice as long after every attempt that fails, up to 30 s, and starts again once it was connected" do
    broker(*["no server"] * 7, [], []).subscribe("topic") { nil }
    expect(waits).to eq([1, 2, 4, 8, 16, 30, 30, 1, 1])
  end

  it "gives up a lost connection before it makes another, and tells about every loss and every return" do
    broker = broker([], ["no server"], "no server")
    broker.on_reconnect { broker.log << :told }
    broker.subscribe("topic") { nil }
    expect(broker.log).to eq(%i[connect disconnect connect told disconnect connect disconnect connect
                                told])
    expect(events).to eq(%i[disconnect reconnect disconnect reconnect])
  end

  describe "the first subscription" do
    before { stub_const("#{described_class}::FIRST_CONNECTION", 5) }

    def seconds
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    end

    it "does not wait any longer once the first attempt to connect has failed" do
      broker = broker("no server")
      allow(broker).to receive(:sleep) { Thread::Queue.new.pop }
      expect(seconds { broker.subscribe("topic") { nil } }).to be < 4
      expect(broker.log).to eq(%i[connect disconnect])
    end

    it "does not wait in a fiber that would stop the whole thread" do
      received = Thread::Queue.new
      broker = broker([%w[topic x]])
      allow(broker).to receive(:connect).and_wrap_original do |connect|
        Async::Task.current.yield
        connect.call
      end
      blocking = Fiber.new(blocking: true) { broker.subscribe("topic") { |payload| received << payload } }
      expect(seconds { blocking.resume }).to be < 4
      expect(received.pop).to eq("x")
    end
  end

  it "asks the server for an answer before it uses a connection that was idle for a second", async: false do
    broker = broker()
    broker.define_singleton_method(:publish) { |payload| exclusively(-> { log << payload }) { nil } }
    broker.define_singleton_method(:check_publisher) { log << :check }
    [100, 100.5, 101.5, 102].each do |time|
      allow(Process).to receive(:clock_gettime).and_return(time)
      broker.publish(time)
    end
    expect(broker.log).to eq([100, 100.5, :check, 101.5, 102])
  end

  it "receives again after #close when somebody subscribes" do
    received = []
    broker = broker(nil, [%w[topic x]])
    broker.subscribe("topic") { nil }
    broker.close
    broker.subscribe("topic") { |payload| received << payload }
    expect(received).to eq(["x"])
  end

  it "does not keep the reactor running" do
    broker = remote.new
    process = Thread.new { Sync { broker.subscribe("topic") { nil } } }
    expect(process.join(10)).to be(process)
  end

  it "needs a reactor" do
    broker = remote.new
    process = Thread.new { broker.subscribe("topic") { nil } }.tap { |thread| thread.report_on_exception = false }
    expect { process.join }.to raise_error(GraphQL::Error, /must subscribe inside an Async reactor/)
  end
end

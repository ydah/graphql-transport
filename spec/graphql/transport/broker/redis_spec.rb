# frozen_string_literal: true

require "securerandom"

RSpec.describe GraphQL::Transport::Broker::Redis, :async do
  let(:url) { ENV.fetch("REDIS_URL", "redis://localhost:6379") }
  let(:client_name) { "graphql-transport-spec-#{SecureRandom.hex(4)}" }
  let(:subscriber) { described_class.new(url: url, id: client_name) }
  let(:publisher) { described_class.new(url: url) }
  let(:admin) { RedisClient.new(url: url) }
  let(:channel) { "graphql-transport:spec:#{SecureRandom.hex(4)}" }
  let(:received) { Thread::Queue.new }

  after do
    [subscriber, publisher].each(&:close)
    admin.close
  end

  def subscribers(channel_name = channel) = admin.call("PUBSUB", "NUMSUB", channel_name).last

  def wait_until(timeout: 15)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      raise "condition not met within #{timeout}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
  end

  # Kills only this spec's subscriber connection, found by its client name and the pubsub flag.
  def kill_subscriber_connection
    line = admin.call("CLIENT", "LIST").lines.find do |l|
      l.include?(" name=#{client_name} ") && l[/ flags=(\S+)/, 1].include?("P")
    end
    admin.call("CLIENT", "KILL", "ID", line[/\Aid=(\d+)/, 1])
  end

  it "delivers a payload published by another instance" do
    subscriber.subscribe(channel) { |payload| received << payload }
    wait_until { subscribers == 1 }
    publisher.publish(channel, "hello")
    expect(received.pop(timeout: 2)).to eq("hello")
  end

  it "delivers what is published as soon as the first #subscribe has returned" do
    publisher.publish("nobody", "connects")
    subscriber.subscribe(channel) { |payload| received << payload }
    publisher.publish(channel, "at once")
    expect(received.pop(timeout: 2)).to eq("at once")
  end

  it "accepts clients although Redis cannot be reached" do
    unreachable = described_class.new(url: "redis://127.0.0.1:1")
    stub_const("GraphQL::Transport::Broker::Remote::FIRST_CONNECTION", 0.05)
    allow(Console).to receive(:warn)
    unreachable.subscribe(channel) { nil }
  ensure
    unreachable.close
  end

  it "stops delivering after unsubscribe" do
    subscriber.subscribe(channel) { |payload| received << payload }
    wait_until { subscribers == 1 }
    subscriber.unsubscribe(channel)
    wait_until { subscribers.zero? }
    publisher.publish(channel, "late")
    expect(received.pop(timeout: 0.3)).to be_nil
  end

  it "reconnects after the connection drops and subscribes to its channels again" do
    other = "#{channel}:other"
    subscriber.subscribe(channel) { |payload| received << payload }
    subscriber.subscribe(other) { |payload| received << "other:#{payload}" }
    wait_until { subscribers == 1 && subscribers(other) == 1 }

    kill_subscriber_connection
    wait_until { subscribers.zero? }
    wait_until { subscribers == 1 && subscribers(other) == 1 }

    publisher.publish(channel, "after reconnect")
    publisher.publish(other, "too")
    expect([received.pop(timeout: 2), received.pop(timeout: 2)]).to eq(["after reconnect", "other:too"])
  end

  it "keeps reconnecting when Redis answers the reconnection with an error" do
    connections = 0
    refuse = Module.new do
      define_method(:connect) do |config, &block|
        connections += 1
        raise RedisClient::CommandError, "LOADING Redis is loading the dataset in memory" if connections == 2

        super(config, &block)
      end
    end
    broker = described_class.new(url: url, id: client_name, middlewares: [refuse])
    broker.subscribe(channel) { |payload| received << payload }
    wait_until { subscribers == 1 }
    kill_subscriber_connection
    wait_until { subscribers.zero? }
    wait_until(timeout: 8) { subscribers == 1 }
    publisher.publish(channel, "after the error")
    expect(received.pop(timeout: 2)).to eq("after the error")
  ensure
    broker&.close
  end

  it "keeps an idle connection that answers, and replaces one that does not" do
    stub_const("GraphQL::Transport::Broker::Remote::HEARTBEAT", 0.2)
    stub_const("GraphQL::Transport::Broker::Remote::TIMEOUT", 2)
    proxy = SilentProxy.new(URI(url).host, URI(url).port || 6379)
    reconnects = 0
    broker = described_class.new(url: URI(url).tap { |uri| uri.port = proxy.port }.to_s)
    ActiveSupport::Notifications.subscribed(->(*) { reconnects += 1 }, "broker.graphql_transport") do
      broker.subscribe(channel) { |payload| received << payload }
      wait_until { subscribers == 1 }
      sleep 0.7
      publisher.publish(channel, "after a while")
      expect(received.pop(timeout: 2)).to eq("after a while")
      expect(reconnects).to eq(0)

      proxy.silence
      wait_until { reconnects == 1 }
      wait_until { publisher.publish(channel, "after reconnect") && !received.empty? }
    end
  ensure
    broker&.close
    proxy&.close
  end

  it "notices before it publishes that the server closed the idle connection" do
    stub_const("GraphQL::Transport::Broker::Remote::IDLE", 0)
    broker = described_class.new(url: url, id: "#{client_name}-publisher")
    subscriber.subscribe(channel) { |payload| received << payload }
    wait_until { subscribers == 1 }
    broker.publish(channel, "before")
    line = admin.call("CLIENT", "LIST").lines.find { |l| l.include?(" name=#{client_name}-publisher ") }
    admin.call("CLIENT", "KILL", "ID", line[/\Aid=(\d+)/, 1])
    broker.publish(channel, "after")
    expect([received.pop(timeout: 2), received.pop(timeout: 2)]).to eq(%w[before after])
    expect(received.pop(timeout: 0.2)).to be_nil
  ensure
    broker&.close
  end

  it "publishes broker.graphql_transport when it reconnects" do
    events = []
    callback = ->(_name, _start, _finish, _id, payload) { events << payload }
    ActiveSupport::Notifications.subscribed(callback, "broker.graphql_transport") do
      subscriber.subscribe(channel) { |payload| received << payload }
      wait_until { subscribers == 1 }
      kill_subscriber_connection
      wait_until { events.any? }
    end
    expect(events).to eq([{ event: :reconnect }])
  end

  it "lets Transport::Subscriptions release the channel when the last subscriber leaves" do
    broker = subscriber
    schema = Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      subscription TestApp::SubscriptionType
      use GraphQL::Transport::Subscriptions, broker: broker
    end
    session = Class.new do
      def deliver(_operation_id, _payload) = nil
      def bind_subscription(_operation_id, subscription_id) = subscription_id
      def unbind_subscription(_operation_id, _subscription_id) = nil
    end.new
    topic_channel = "graphql-transport:event:::postUpdated:id:#{client_name}"
    query = "subscription { postUpdated(id: \"#{client_name}\") { post { title } } }"
    ids = Array.new(2) do |n|
      schema.execute(query,
                     context: { transport: { session: session, operation_id: n.to_s } }).context[:subscription_id]
    end
    wait_until { subscribers(topic_channel) == 1 }

    schema.subscriptions.delete_subscription(ids.first)
    sleep 0.2
    expect(subscribers(topic_channel)).to eq(1)
    schema.subscriptions.delete_subscription(ids.last)
    wait_until { subscribers(topic_channel).zero? }
  end
end

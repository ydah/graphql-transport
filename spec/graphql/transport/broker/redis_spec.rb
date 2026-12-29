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

  # The commands that a client sends, except those of a connection that subscribes.
  def recording(commands)
    Module.new do
      define_method(:call) do |command, config, &block|
        commands << command.first
        super(command, config, &block)
      end
    end
  end

  def connections(name = client_name) = admin.call("CLIENT", "LIST").scan(" name=#{name} ").size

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

  it "closes its connections" do
    broker = described_class.new(url: url, id: client_name)
    broker.subscribe(channel) { nil }
    broker.publish(channel, "x")
    wait_until { connections == 2 }
    broker.close
    wait_until { connections.zero? }
  end

  it "publishes from a fiber that cannot wait for the one that is publishing, on a connection that it closes" do
    subscriber.subscribe(channel) { |payload| received << payload }
    broker = described_class.new(url: url, id: "#{client_name}-publisher")
    first = Async { broker.publish(channel, "1") }
    Fiber.new(blocking: true) { broker.publish(channel, "2") }.resume
    first.wait
    expect(Array.new(2) { received.pop(timeout: 2) }).to contain_exactly("1", "2")
    wait_until { connections("#{client_name}-publisher") == 1 }
  ensure
    broker&.close
  end

  # Ruby 3.4 waited forever within the first tens of these connections. GraphQL::Dataloader has such fibers.
  it "connects in fibers that cannot wait for others", async: false do
    process = Thread.new do
      Sync do
        100.times do
          broker = described_class.new(url: url)
          Fiber.new(blocking: true) { broker.publish(channel, "x") }.resume
          broker.close
        end
      end
    end
    expect(process.join(60)).to be(process)
  end

  it "raises in such a fiber when it cannot connect" do
    broker = described_class.new(url: "redis://localhost:1")
    publish = -> { Fiber.new(blocking: true) { broker.publish(channel, "x") }.resume }
    expect { expect(&publish).to raise_error(RedisClient::CannotConnectError) }.not_to output.to_stderr
  end

  it "asks whether the connection still works only when it has not published for a while" do
    commands = []
    broker = described_class.new(url: url, middlewares: [recording(commands)])
    3.times { broker.publish(channel, "x") }
    expect(commands).to eq(%w[PUBLISH] * 3)
    stub_const("GraphQL::Transport::Broker::Remote::IDLE", 0)
    broker.publish(channel, "x")
    expect(commands.last(2)).to eq(%w[PING PUBLISH])
  ensure
    broker&.close
  end

  it "delivers a message that comes before the answer to its question whether the connection still works" do
    stub_const("GraphQL::Transport::Broker::Remote::HEARTBEAT", 0.05)
    text = ->(*parts) { parts.map { |part| "$#{part.bytesize}\r\n#{part}\r\n" }.join }
    server = TCPServer.new("127.0.0.1", 0)
    redis = Thread.new do
      client = server.accept
      while (line = client.gets)
        case line.chomp
        when "SUBSCRIBE" then client.write("*3\r\n", text.call("subscribe", channel), ":1\r\n")
        when "PING" then client.write("*3\r\n", text.call("message", channel, "x"), "*2\r\n", text.call("pong", ""))
        end
      end
    end
    broker = described_class.new(url: "redis://127.0.0.1:#{server.addr[1]}", protocol: 2)
    broker.subscribe(channel) { |payload| received << payload }
    expect(received.pop(timeout: 5)).to eq("x")
  ensure
    broker&.close
    redis&.join
    server&.close
  end

  it "connects again although nobody is subscribed at the moment" do
    events = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { events << payload[:event] }, "broker.graphql_transport") do
      subscriber.subscribe(channel) { nil }
      subscriber.unsubscribe(channel)
      admin.call("CLIENT", "KILL", "ID", admin.call("CLIENT", "LIST")[/^id=(\d+) .* name=#{client_name} /, 1])
      wait_until { events.size == 2 }
    end
    expect(events).to eq(%i[disconnect reconnect])
    subscriber.subscribe(channel) { |payload| received << payload }
    wait_until { subscribers == 1 }
    publisher.publish(channel, "after reconnect")
    expect(received.pop(timeout: 2)).to eq("after reconnect")
  end

  it "reconnects after the connection drops and subscribes to its channels again" do
    other = "#{channel}:other"
    left = "#{channel}:left"
    subscriber.subscribe(left) { nil }
    subscriber.unsubscribe(left)
    subscriber.subscribe(channel) { |payload| received << payload }
    subscriber.subscribe(other) { |payload| received << "other:#{payload}" }
    wait_until { subscribers == 1 && subscribers(other) == 1 }

    kill_subscriber_connection
    wait_until { subscribers.zero? }
    wait_until { subscribers == 1 && subscribers(other) == 1 }

    expect(subscribers(left)).to eq(0)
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
    count = ->(*, payload) { reconnects += 1 if payload[:event] == :reconnect }
    ActiveSupport::Notifications.subscribed(count, "broker.graphql_transport") do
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

  it "publishes broker.graphql_transport when it loses the connection and when it has a new one" do
    events = []
    callback = ->(_name, _start, _finish, _id, payload) { events << payload }
    ActiveSupport::Notifications.subscribed(callback, "broker.graphql_transport") do
      subscriber.subscribe(channel) { |payload| received << payload }
      wait_until { subscribers == 1 }
      kill_subscriber_connection
      wait_until { events.size == 2 }
    end
    expect(events).to match([{ event: :disconnect, error: a_kind_of(RedisClient::ConnectionError) },
                             { event: :reconnect, duration: be_between(1, 5) }])
  end

  it "publishes one disconnect however many attempts to connect fail" do
    events = []
    attempts = 0
    password = lambda do |_username|
      attempts += 1
      raise "the secret store is down" if attempts <= 2
    end
    broker = described_class.new(url: url, password: password)
    ActiveSupport::Notifications.subscribed(->(*, payload) { events << payload }, "broker.graphql_transport") do
      broker.subscribe(channel) { |payload| received << payload }
      wait_until(timeout: 8) { subscribers == 1 && events.size > 1 }
    end
    expect(events).to match([{ event: :disconnect, error: have_attributes(message: "the secret store is down") },
                             { event: :reconnect, duration: be_between(3, 8) }])
  ensure
    broker.close
  end

  it "connects again after any error, such as one of a password proc" do
    asked = 0
    password = lambda do |_username|
      asked += 1
      raise "the secret store is down" if asked == 1
    end
    broker = described_class.new(url: url, password: password)
    expect(Console).to receive(:warn).once
    broker.subscribe(channel) { |payload| received << payload }
    wait_until { subscribers == 1 }
    publisher.publish(channel, "at last")
    expect(received.pop(timeout: 2)).to eq("at last")
  ensure
    broker.close
  end

  it "goes on when a subscriber of these events raises an error" do
    expect(Console).to receive(:error).twice
    ActiveSupport::Notifications.subscribed(->(*) { raise "metrics are down" }, "broker.graphql_transport") do
      subscriber.subscribe(channel) { |payload| received << payload }
      kill_subscriber_connection
      wait_until { subscribers.zero? }
      wait_until { subscribers == 1 }
      publisher.publish(channel, "after reconnect")
      expect(received.pop(timeout: 2)).to eq("after reconnect")
    end
  end

  describe "with reconnect_clients: true" do
    include SessionHelpers

    let(:schema) do
      broker = subscriber
      Class.new(GraphQL::Schema) do
        query TestApp::QueryType
        subscription TestApp::SubscriptionType
        use GraphQL::Transport::Subscriptions, broker: broker, reconnect_clients: true
      end
    end

    def drop
      wait_until { admin.call("CLIENT", "LIST").include?(" name=#{client_name} ") }
      kill_subscriber_connection
    end

    it "makes the clients that may have missed something connect again" do
      key = ->(context) { context[:user] }
      subscribed = acknowledged(schema: schema)
      subscribe_post(subscribed, "1", client_name, "post { title }")
      settle(subscribed)
      keyed = acknowledged(schema: schema, connection_key: key)
      idle = acknowledged(schema: schema, user: nil, connection_key: key)
      drop
      [subscribed, keyed].each do |socket|
        expect(socket.receive(timeout: 15)).to eq("close" => [1012, "Service restart"])
      end
      settle(idle)
    end

    it "aborts responses with Server-Sent Events, also in the single connection mode" do
      app = GraphQL::Transport::SSE::App.new(schema: schema, allowed_origins: :any, single_connection: true)
      request = lambda do |method, path = "/"|
        query = "subscription { postUpdated(id: \"#{client_name}\") { post { title } } }"
        input = JSON.generate(query: query, extensions: { operationId: "1" })
        app.call(Rack::MockRequest.env_for(path, method: method, input: input, "CONTENT_TYPE" => "application/json",
                                                 "HTTP_ACCEPT" => "text/event-stream"))
      end
      single = request.call("POST").last
      path = "/?token=#{request.call("PUT").last.first}"
      shared = request.call("GET", path).last
      expect(request.call("POST", path).first).to eq(202)
      drop
      [single, shared].each do |body|
        expect { 3.times { body.read } }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted, /missed events/)
      end
      expect(schema.subscriptions.topic_count).to eq(0)
    end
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

# frozen_string_literal: true

RSpec.describe "connection_key", :async do
  include SessionHelpers

  let(:options) { { connection_key: ->(context) { context[:user] } } }
  let(:broker) { TestApp::Schema.subscriptions.broker }

  def disconnect(key) = TestApp::Schema.subscriptions.disconnect(key)
  def channels = broker.instance_variable_get(:@handlers).keys.grep(/connection:/)

  describe "over a WebSocket" do
    it "closes every connection with the key, and no other" do
      alices = Array.new(2) { acknowledged(user: "alice", **options) }
      others = [acknowledged(user: "bob", **options), acknowledged(user: nil, **options), acknowledged]
      disconnect("alice")
      alices.each { |socket| expect(socket.receive).to eq("close" => [4403, "Forbidden"]) }
      settle(*others)
      sessions.first(2).each { |socket, task| socket.disconnect && task.wait }
      expect(channels).to eq(["graphql-transport:connection:TestApp::Schema:bob"])
    end

    it "compares the key as text" do
      socket = acknowledged(**options, connection_key: ->(_context) { 42 })
      disconnect("42")
      expect(socket.receive).to eq("close" => [4403, "Forbidden"])
    end

    it "compares the bytes of a key, whose encoding a broker does not keep" do
      ["Zoë", "Zoë".b].permutation(2) do |given, asked|
        socket = acknowledged(**options, connection_key: ->(_context) { given })
        disconnect(asked)
        expect(socket.receive).to eq("close" => [4403, "Forbidden"])
      end
    end

    it "compares the bytes of a topic too" do
      socket = acknowledged
      subscribe_post(socket, "1", "Zoë", "post { title }")
      settle(socket)
      TestApp::Schema.subscriptions.trigger(:post_updated, { id: "Zoë".b }, { "id" => "1", "title" => "x" })
      expect(socket.receive.dig("payload", "data", "postUpdated", "post", "title")).to eq("x")
    end

    it "closes the connections of its own schema when two share a broker" do
      schemas = %w[FirstSchema SecondSchema].map do |name|
        stub_const(name, Class.new(GraphQL::Schema))
        shared = broker
        Object.const_get(name).class_eval do
          query TestApp::QueryType
          subscription TestApp::SubscriptionType
          use GraphQL::Transport::Subscriptions, broker: shared
        end
        Object.const_get(name)
      end
      first, second = schemas.map { |schema| acknowledged(schema: schema, **options) }
      [first, second].each { |socket| subscribe_post(socket, "1", "shared", "post { title }") }
      settle(first, second)
      schemas.first.subscriptions.trigger(:post_updated, { id: "shared" }, { "id" => "shared", "title" => "x" })
      expect(first.receive.dig("payload", "data", "postUpdated", "post", "title")).to eq("x")
      schemas.first.subscriptions.disconnect("alice")
      expect(first.receive).to eq("close" => [4403, "Forbidden"])
      settle(second)
      schemas.last.subscriptions.disconnect("alice")
      expect(second.receive).to eq("close" => [4403, "Forbidden"])
    end

    it "refuses a key that is an object, which no other process would have" do
      expect { disconnect(Object.new) }.to raise_error(ArgumentError, /key of a connection.*Object/)
    end

    it "leaves nothing behind when the clients leave" do
      2.times { acknowledged(**options) }
      sessions.each { |socket, task| socket.disconnect && task.wait }
      expect(channels).to be_empty
    end

    it "closes with 4500 when connection_key raises" do
      socket = start(connection_key: ->(_context) { raise "failed" })
      expect(Console).to receive(:error).with(anything, an_object_having_attributes(message: "failed"))
      socket.send_json(type: "connection_init")
      expect(socket.receive).to eq("close" => [4500, "Internal server error"])
    end
  end

  describe "over Server-Sent Events" do
    let(:users) { %w[alice bob] }
    let(:app) do
      GraphQL::Transport::SSE::App.new(schema: TestApp::Schema, allowed_origins: :any, single_connection: true,
                                       on_connect: ->(*) { { user: users.shift } }, **options)
    end

    def request(method, path = "/", query = "subscription { greeted { greeting } }")
      input = JSON.generate(query: query, extensions: { operationId: "1" })
      app.call(Rack::MockRequest.env_for(path, method: method, input: input, "CONTENT_TYPE" => "application/json",
                                               "HTTP_ACCEPT" => "text/event-stream"))
    end

    def expect_aborted(body)
      expect { 3.times { body.read } }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted, /revoked/)
    end

    it "aborts the responses with the key" do
      alice, bob = Array.new(2) { request("POST").last }
      disconnect("alice")
      sleep 0.01
      expect_aborted(alice)
      expect(bob.read).to include("greeting")
      [alice, bob].each(&:close)
      expect(channels).to be_empty
    end

    it "leaves nothing behind when the server stops the task that closes a response" do
      topics = TestApp::Schema.subscriptions.topic_count
      body = request("POST", "/", 'subscription { postUpdated(id: "1") { post { id } } }').last
      allow(broker).to receive(:unsubscribe).and_wrap_original do |unsubscribe, channel|
        unsubscribe.call(channel)
        sleep 0.05 # as a broker on the network
      end
      closing = Async { body.close }
      closing.stop
      expect([channels, TestApp::Schema.subscriptions.topic_count]).to eq([[], topics])
    end

    it "goes on when closing one of the connections raises an error" do
      users.replace(%w[alice alice alice])
      bodies = Array.new(3) { request("POST").last }
      failing = ->(*) { raise "metrics are down" }
      expect(Console).to receive(:error).at_least(:once)
      ActiveSupport::Notifications.subscribed(failing, "disconnect.graphql_transport") do
        disconnect("alice")
        sleep 0.01
      end
      bodies.each { |body| expect_aborted(body) }
    end

    it "does not keep a shared stream that closes while connection_key runs" do
      keys = 0
      options[:connection_key] = lambda do |context|
        sleep 0.02 if (keys += 1) == 2 # for the operation
        context[:user]
      end
      path = "/?token=#{request("PUT").last.first}"
      body = request("GET", path).last
      operation = Async { request("POST", path) }
      body.close
      operation.wait
      expect(channels).to be_empty
    end

    it "aborts a shared stream by the key of its reservation or of an operation" do
      %w[alice bob].each do |key|
        users.replace(%w[alice bob])
        path = "/?token=#{request("PUT").last.first}"
        body = request("GET", path).last
        expect(request("POST", path).first).to eq(202)
        disconnect(key)
        sleep 0.01
        expect_aborted(body)
        expect(channels).to be_empty
      end
    end

    it "ends a stream that nobody has opened yet" do
      path = "/?token=#{request("PUT").last.first}"
      disconnect("alice")
      sleep 0.01
      expect(request("GET", path).first).to eq(404)
    end

    it "does not subscribe an operation whose client is disconnected while it starts" do
      topics = TestApp::Schema.subscriptions.topic_count
      allow(GraphQL::Transport::Execution).to receive(:run).and_wrap_original do |run, *args, **kwargs|
        disconnect("alice")
        sleep 0.01
        run.call(*args, **kwargs)
      end
      body = request("POST").last
      expect(TestApp::Schema.subscriptions.topic_count).to eq(topics)
      expect_aborted(body)
    end
  end

  it "waits for the commit, so that on_connect sees the change" do
    commit = nil
    record = Module.new { define_singleton_method(:after_all_transactions_commit) { |&block| commit = block } }
    stub_const("ActiveRecord", record)
    socket = acknowledged(**options)
    disconnect("alice")
    settle(socket)
    commit.call
    expect(socket.receive).to eq("close" => [4403, "Forbidden"])
  end

  it "refuses nil, which no connection has" do
    expect { disconnect(nil) }.to raise_error(ArgumentError, /key of a connection.*NilClass/)
  end

  it "needs the plugin in the schema" do
    schema = Class.new(GraphQL::Schema) { query TestApp::QueryType }
    [GraphQL::Transport::WebSocket::App, GraphQL::Transport::SSE::App].each do |app|
      expect { app.new(schema: schema, allowed_origins: [], **options) }
        .to raise_error(ArgumentError, /connection_key needs `use GraphQL::Transport::Subscriptions`/)
      expect { app.new(schema: TestApp::Schema, allowed_origins: [], connection_key: -> {}) }
        .to raise_error(ArgumentError, /connection_key must be callable with the context/)
    end
  end
end

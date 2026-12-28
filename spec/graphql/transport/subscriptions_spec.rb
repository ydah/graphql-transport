# frozen_string_literal: true

require "graphql/transport/broker/remote"

RSpec.describe GraphQL::Transport::Subscriptions, :async do
  include SessionHelpers

  # Like Redis, registers the handler and then gives up the fiber while the command is written.
  let(:broker) do
    Class.new(GraphQL::Transport::Broker::Memory) do
      attr_reader :handlers

      def subscribe(...) = super.tap { sleep 0.1 }
    end.new
  end

  let(:schema) do
    broker = self.broker
    Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      subscription TestApp::SubscriptionType
      use GraphQL::Transport::Subscriptions, broker: broker
    end
  end

  def delivered(&)
    events = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { events << payload }, "deliver.graphql_transport", &)
    events.map { |event| event.slice(:count, :failed) }
  end

  it "completes every subscriber of a broadcast that ends without a last value" do
    sockets = Array.new(3) { acknowledged }
    sockets.each { |socket| subscribe_post(socket, "1", "stop-all", "post { title }") }
    settle(*sockets)
    expect(delivered { trigger("stop-all", "stop") }).to eq([{ count: 0, failed: 0 }])
    expect(sockets.map(&:receive)).to all(eq("id" => "1", "type" => "complete"))
  end

  it "goes on with the others of a broadcast when one of them leaves" do
    sockets = Array.new(3) { acknowledged }
    sockets.each { |socket| subscribe_post(socket, "1", "one-leaves", "post { title }") }
    settle(*sockets)
    sockets.first.send_json(id: "1", type: "complete")
    settle(sockets.first)
    expect(delivered { trigger("one-leaves", "x") }).to eq([{ count: 2, failed: 0 }])
    expect(sockets.drop(1).map { |socket| socket.receive["type"] }).to eq(%w[next next])
    expect(sockets.first).to be_silent
  end

  it "sends nothing for an update that the subscription skips" do
    skips = Class.new(TestApp::PostUpdated) do
      graphql_name "SkippingPostUpdated"
      self.updates = 0
      define_method(:update) { |id:| object["title"] == "skip" ? :no_update : super(id: id) }
    end
    root = Class.new(GraphQL::Schema::Object) do
      graphql_name "Subscription"
      field :post_updated, subscription: skips
    end
    schema = Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      subscription root
      use GraphQL::Transport::Subscriptions
    end
    socket = acknowledged(schema: schema)
    subscribe_post(socket, "1", "1", "post { title }")
    settle(socket)
    counts = delivered do
      %w[skip x].each { |title| schema.subscriptions.trigger(:post_updated, { id: "1" }, { "title" => title }) }
    end
    expect(counts).to eq([{ count: 0, failed: 0 }, { count: 1, failed: 0 }])
    expect(socket.receive.dig("payload", "data", "postUpdated", "post", "title")).to eq("x")
  end

  it "delivers a result that the application made" do
    socket = acknowledged
    subscribe_post(socket, "1", "made", "post { title }")
    settle(socket)
    id = nil
    allow(TestApp::Schema.subscriptions).to receive(:read_subscription).and_wrap_original do |read, given|
      read.call(id = given)
    end
    trigger("made", "x")
    socket.receive
    TestApp::Schema.subscriptions.deliver(id, { "data" => { "a" => 1 } })
    expect(socket.receive).to eq("id" => "1", "type" => "next", "payload" => { "data" => { "a" => 1 } })
  end

  it "delivers to every subscriber, in order, although the task that triggers is stopped" do
    slow = Class.new(TestApp::PostUpdated) do
      graphql_name "SlowPostUpdated"
      self.updates = 0
      define_method(:update) { |id:| super(id: id).tap { sleep 0.05 } }
    end
    subscription_type = Class.new(GraphQL::Schema::Object) do
      graphql_name "Subscription"
      field :post_updated, subscription: slow
    end
    schema = Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      subscription subscription_type
      use GraphQL::Transport::Subscriptions
    end
    sockets = Array.new(2) { acknowledged(schema: schema) }
    sockets.each { |socket| subscribe_post(socket, "1", "1", "post { title }") }
    settle(*sockets)
    trigger = lambda do |title|
      Async { schema.subscriptions.trigger(:post_updated, { id: "1" }, { "id" => "1", "title" => title }) }
    end
    %w[a b].map { |title| trigger.call(title) }.each(&:stop)
    results = sockets.map { |socket| Array.new(2) { socket.receive.dig("payload", "data", "postUpdated", "post") } }
    expect(results).to eq([[{ "title" => "a" }, { "title" => "b" }]] * 2)
  end

  describe "concurrency:" do
    let(:running) { [] }
    let(:counts) { [] }

    let(:waiting) do
      running = self.running
      counts = self.counts
      Class.new(TestApp::PostUpdated) do
        graphql_name "WaitingPostUpdated"
        self.updates = 0
        define_method(:update) do |id:|
          counts << running.push(id).size
          raise "broken" if object["title"] == "bad" && context[:transport][:operation_id] == "2"

          super(id: id).tap { sleep 0.02 }
        ensure
          running.pop
        end
      end
    end

    def schema_with(**options)
      waiting = self.waiting
      subscription_type = Class.new(GraphQL::Schema::Object) do
        graphql_name "Subscription"
        field :post_updated, subscription: waiting
      end
      Class.new(GraphQL::Schema) do
        query TestApp::QueryType
        subscription subscription_type
        use GraphQL::Transport::Subscriptions, **options
      end
    end

    # The titles that each of 6 clients receives. The update "bad" fails for the second one.
    def deliver(schema)
      sockets = Array.new(6) { acknowledged(schema: schema) }
      sockets.each.with_index(1) { |socket, id| subscribe_post(socket, id.to_s, "1", "post { title }") }
      settle(*sockets)
      %w[a bad b].each do |title|
        schema.subscriptions.trigger(:post_updated, { id: "1" }, { "id" => "1", "title" => title })
      end
      sockets.map.with_index(1) do |socket, id|
        Array.new(id == 2 ? 2 : 3) { socket.receive.dig("payload", "data", "postUpdated", "post", "title") }
      end
    end

    it "runs that many updates of an event at once, and keeps the events in order when one fails" do
      expect(deliver(schema_with(concurrency: 4))).to eq([%w[a bad b], %w[a b], *([%w[a bad b]] * 4)])
      expect(counts.max).to eq(4)
    end

    it "runs one by one by default" do
      deliver(schema_with)
      expect(counts.max).to eq(1)
    end

    it "leaves no update running behind when it gives up an event, which the next one would overtake" do
      schema = schema_with(concurrency: 2, shared_dataloader: true)
      sockets = Array.new(2) { |i| acknowledged(schema: schema).tap { |socket| subscribe_post(socket, i.to_s, "1") } }
      settle(*sockets)
      made = 0
      allow(schema.dataloader_class).to receive(:new).and_wrap_original do |make, *args|
        raise "no dataloader" if (made += 1) == 1

        make.call(*args)
      end
      expect(Console).to receive(:error).with(anything, /Handler for .* failed/, anything)
      schema.subscriptions.trigger(:post_updated, { id: "1" }, { "id" => "1", "title" => "x" })
      expect(sockets).to all(be_silent)
    end

    it "refuses less than 1" do
      expect { schema_with(concurrency: 0) }.to raise_error(ArgumentError, /at least 1/)
    end
  end

  describe "shared_dataloader:" do
    let(:fetches) { [] }

    let(:source) do
      fetches = self.fetches
      Class.new(GraphQL::Dataloader::Source) do
        define_method(:fetch) do |titles|
          fetches.concat(titles)
          sleep 0.01
          titles.map(&:upcase)
        end
      end
    end

    def schema_with(dataloader: GraphQL::Dataloader, **options)
      source = self.source
      loading = Class.new(TestApp::PostUpdated) do
        graphql_name "LoadingPostUpdated"
        self.updates = 0
        define_method(:update) do |id:|
          title = self.dataloader.with(source).load(object["title"])
          raise "broken" if title == "BAD" && context[:transport][:operation_id] == "2"

          { post: { "id" => id, "title" => title } }
        end
      end
      subscription_type = Class.new(GraphQL::Schema::Object) do
        graphql_name "Subscription"
        field :post_updated, subscription: loading
      end
      Class.new(GraphQL::Schema) do
        query TestApp::QueryType
        subscription subscription_type
        use dataloader
        use GraphQL::Transport::Subscriptions, **options
      end
    end

    # The titles that each of 4 clients receives. The update "bad" fails for the second one.
    def deliver(schema, *titles)
      sockets = Array.new(4) { acknowledged(schema: schema) }
      sockets.each.with_index(1) { |socket, id| subscribe_post(socket, id.to_s, "1", "post { title }") }
      settle(*sockets)
      titles.each { |title| schema.subscriptions.trigger(:post_updated, { id: "1" }, { "title" => title }) }
      sockets.map.with_index(1) do |socket, id|
        Array.new(id == 2 ? (titles - ["bad"]).size : titles.size) do
          socket.receive.dig("payload", "data", "postUpdated", "post", "title")
        end
      end
    end

    it "loads a record once for the subscribers of an event, and again for the next event" do
      expect(deliver(schema_with(shared_dataloader: true), "a", "a")).to eq([%w[A A]] * 4)
      expect(fetches).to eq(%w[a a])
    end

    it "does not use the dataloader of a result that failed again" do
      expect(deliver(schema_with(shared_dataloader: true), "bad", "b")).to eq([%w[BAD B], %w[B], *([%w[BAD B]] * 2)])
      expect(fetches).to eq(%w[bad bad b])
    end

    it "gives results that are made at the same time a dataloader each" do
      skip "it stops forever in a reactor" if Gem::Version.new(GraphQL::VERSION) < Gem::Version.new("2.6.5")

      schema = schema_with(dataloader: GraphQL::Dataloader::AsyncDataloader, shared_dataloader: true, concurrency: 2)
      expect(deliver(schema, "a")).to eq([%w[A]] * 4)
      expect(fetches).to eq(%w[a a])
    end

    it "loads for each subscriber by default" do
      expect(deliver(schema_with, "a")).to eq([%w[A]] * 4)
      expect(fetches).to eq(%w[a] * 4)
    end
  end

  it "publishes from a fiber that cannot wait for the one that is publishing" do
    remote = Class.new(GraphQL::Transport::Broker::Remote) do
      def publish(_channel, payload) = exclusively(-> { sleep(0.05) && "shared #{payload}" }) { "own #{payload}" }
    end.new
    first = Async { remote.publish("topic", 1) }
    blocking = Fiber.new(blocking: true) { remote.publish("topic", 2) }.resume
    expect([first.wait, blocking, remote.publish("topic", 3)]).to eq(["shared 1", "own 2", "shared 3"])
  end

  it "sends an event when Active Record's transactions have been committed" do
    commit = nil
    record = Module.new { define_singleton_method(:after_all_transactions_commit) { |&block| commit = block } }
    stub_const("ActiveRecord", record)
    socket = acknowledged
    subscribe_post(socket, "1", "in-transaction", "post { title }")
    settle(socket)
    allow(TestApp::Schema.subscriptions.broker).to receive(:publish).and_call_original
    trigger("in-transaction", "x")
    expect(TestApp::Schema.subscriptions.broker).not_to have_received(:publish)
    commit.call
    expect(socket.receive.dig("payload", "data", "postUpdated", "post", "title")).to eq("x")
  end

  it "raises an error of the broker only as long as the transactions can be rolled back" do
    commit = nil
    record = Module.new { define_singleton_method(:after_all_transactions_commit) { |&block| commit = block } }
    stub_const("ActiveRecord", record)
    allow(TestApp::Schema.subscriptions.broker).to receive(:publish).and_raise("no server")
    trigger("in-transaction", "x")
    expect(Console).to receive(:error).with(anything, an_object_having_attributes(message: "no server"))
    expect(ActiveSupport.error_reporter).to receive(:report).with(an_instance_of(RuntimeError),
                                                                  handled: true, severity: :error)
    commit.call
    record.define_singleton_method(:after_all_transactions_commit) { |&block| block.call } # as without a transaction
    expect { trigger("in-transaction", "x") }.to raise_error("no server")
  end

  describe "in a Rails application" do
    around do |example|
      level = ActiveSupport::IsolatedExecutionState.isolation_level
      ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
      example.run
    ensure
      ActiveSupport::IsolatedExecutionState.isolation_level = level
    end

    it "lets the executor see the error of an update, and counts who missed it" do
      seen = []
      executor = Object.new
      executor.define_singleton_method(:wrap) do |&block|
        block.call
      rescue StandardError => e
        seen << e.message
        raise
      end
      stub_const("Rails", Struct.new(:application).new(Struct.new(:executor).new(executor)))
      allow(Console).to receive(:error)
      socket = acknowledged
      subscribe_post(socket, "1", "fails", "post { title }")
      settle(socket)
      allow(TestApp::Schema.subscriptions).to receive(:execute_update).and_raise("no database")
      events = []
      callback = ->(*, payload) { events << payload }
      ActiveSupport::Notifications.subscribed(callback, "deliver.graphql_transport") { trigger("fails", "x") }
      expect(seen).to eq(["no database"])
      expect(events).to eq([{ topic: ":postUpdated:id:fails", count: 0, failed: 1 }])
      expect(Console).to have_received(:error).once
    end

    it "runs operations, updates and callbacks in its executor" do
      wrapped = 0
      executor = Object.new
      executor.define_singleton_method(:wrap) { |&block| (wrapped += 1) && block.call }
      stub_const("Rails", Struct.new(:application).new(Struct.new(:executor).new(executor)))
      socket = acknowledged
      subscribe_post(socket, "1", "in-executor", "post { title }")
      settle(socket)
      trigger("in-executor", "x")
      socket.receive
      expect(wrapped).to eq(4) # on_connect, the operation, reading the event's object, the update
    end

    it "completes the callbacks and the operation of an SSE request before its response ends" do
      executor = Class.new(ActiveSupport::Executor)
      completed = 0
      executor.to_complete { completed += 1 }
      app = GraphQL::Transport::SSE::App.new(schema: TestApp::Schema, allowed_origins: [])
      config = double(reloading_enabled?: false)
      stub_const("Rails", Struct.new(:application).new(Struct.new(:executor, :config).new(executor, config)))
      env = Rack::MockRequest.env_for("/", method: "POST", input: '{"query":"{ ping }"}',
                                           "HTTP_ACCEPT" => "text/event-stream", "CONTENT_TYPE" => "application/json")
      executor.wrap do # as Rails' middleware does for every request
        app.call(env).last.close
        expect(completed).to eq(2)
      end
    end

    it "does without one, as in a script that loads only a part of Rails" do
      stub_const("Rails", Struct.new(:application).new(nil))
      ActiveSupport::IsolatedExecutionState.isolation_level = :thread
      expect(acknowledged).to be_a(FakeSocket)
    end

    it "refuses to mix up the clients of a thread" do
      executor = Class.new { def self.wrap = yield }
      stub_const("Rails", Struct.new(:application).new(Struct.new(:executor).new(executor)))
      ActiveSupport::IsolatedExecutionState.isolation_level = :thread
      calls = 0
      app = GraphQL::Transport::HTTP::App.new(schema: TestApp::Schema, allowed_origins: [],
                                              on_connect: ->(*) { (calls += 1) && false })
      env = Rack::MockRequest.env_for("/", method: "POST", input: '{"query":"{ __typename }"}',
                                           "CONTENT_TYPE" => "application/json")
      expect { app.call(env) }.to raise_error(GraphQL::Error, /isolation_level = :fiber/)
      expect(calls).to eq(0)
      expect(Thread.new { app.call(env).first }.value).to eq(403) # as in Puma, where a thread has one client
    end
  end

  it "makes the results of a time slice in one go" do
    stub_const("GraphQL::Transport::Subscriptions::TIME_SLICE", Process.clock_gettime(Process::CLOCK_MONOTONIC))
    sockets = Array.new(20) { |i| acknowledged(user: "u#{i}").tap { |socket| subscribe_post(socket, "1", "many") } }
    settle(*sockets)
    expect { trigger("many", "first") && sockets.first.receive }.to change { TestApp::PostUpdated.updates }.by(20)
  end

  it "sends results while the other subscribers' are still being made, with events in order" do
    stub_const("GraphQL::Transport::Subscriptions::TIME_SLICE", 0)
    sockets = Array.new(20) { |i| acknowledged(user: "u#{i}").tap { |socket| subscribe_post(socket, "1", "many") } }
    settle(*sockets)
    before = TestApp::PostUpdated.updates
    trigger("many", "first")
    trigger("many", "second")
    titles = [sockets.first.receive]
    expect(TestApp::PostUpdated.updates - before).to be < 20
    sockets.last.send_json(id: "1", type: "complete")
    titles << sockets.first.receive
    expect(titles.map { |message| message["payload"]["data"]["postUpdated"]["post"]["title"] }).to eq(%w[first second])
    others = sockets[1..-2].map { |socket| Array.new(2) { socket.receive["payload"]["data"]["postUpdated"]["post"] } }
    expect(others.map { |posts| posts.map { |post| post["title"] } }).to all(eq(%w[first second]))
    expect(sockets.last.silent?).to be(true)
  end

  it "refuses to trigger with an object that would reach subscribers as its to_s" do
    opaque = Class.new { def self.name = "Post" }.new
    [opaque, { post: opaque }, [1, { "a" => [opaque] }], Struct.new(:id).new(1)].each do |object|
      expect { schema.subscriptions.trigger(:post_updated, { id: "1" }, object) }
        .to raise_error(GraphQL::Error, /cannot send .+: it has neither a GlobalID nor a JSON form. Pass its/)
    end
    fine = { "title" => "#<text>", at: Time.now, list: [nil, 1.5, :symbol] }
    expect { schema.subscriptions.trigger(:post_updated, { id: "1" }, fine) }.not_to raise_error
  end

  it "releases a subscription completed while the broker is still subscribing to its topic" do
    socket = acknowledged(schema: schema)
    subscribe_post(socket, "1", "early-complete")
    socket.send_json(id: "1", type: "complete")
    settle(socket)
    expect(socket.silent?).to be(true)
    expect(broker.handlers).to be_empty
  end

  it "releases a subscription whose client disconnects while the broker is still subscribing" do
    socket = acknowledged(schema: schema)
    subscribe_post(socket, "1", "early-disconnect")
    settle(socket)
    socket.disconnect
    sessions.last.last.wait
    sleep 0.2
    expect(broker.handlers).to be_empty
  end

  # graphql-ruby keeps the events that it writes itself, but not these.
  it "forgets the topics of subscriptions that call write_subscription themselves, alone or next to another one" do
    ticks = Class.new(GraphQL::Schema::Subscription) do
      graphql_name "Ticks"
      field :position, Integer, hash_key: :position
      define_method(:subscribe) do
        write_subscription
        { position: 0 }
      end
    end
    root = Class.new(TestApp::SubscriptionType) do
      graphql_name "Subscription"
      field :ticks, subscription: ticks
    end
    schema = Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      subscription root
      use GraphQL::Transport::Subscriptions
      # Without the rule that a subscription has a single root field.
      define_singleton_method(:static_validator) do
        rules = GraphQL::StaticValidation::ALL_RULES.reject { |rule| rule.name.include?("SubscriptionRoot") }
        GraphQL::StaticValidation::Validator.new(schema: self, rules: rules)
      end
    end
    { "ticks { position }" => 1, "ticks { position } greeted { greeting }" => 2 }.each do |fields, topics|
      socket = acknowledged(schema: schema)
      subscribe(socket, "1", "subscription { #{fields} }")
      expect(socket.receive.dig("payload", "data", "ticks")).to eq("position" => 0)
      expect(schema.subscriptions.topic_count).to eq(topics)
      socket.disconnect
      sessions.last.last.wait
      expect(schema.subscriptions.topic_count).to eq(0), fields
    end
  end

  it "keeps no subscription that is written while the disconnected client's others are deleted" do
    # A broker on the network takes time.
    broker = Class.new(GraphQL::Transport::Broker::Memory) { def unsubscribe(channel) = super.tap { sleep 0.1 } }.new
    slow = Class.new(GraphQL::Schema::Subscription) do
      graphql_name "SlowToSubscribe"
      field :greeting, String, hash_key: :greeting
      define_method(:subscribe) { sleep(0.05) && { greeting: "hello" } }
    end
    root = Class.new(GraphQL::Schema::Object) do
      graphql_name "Subscription"
      field :greeted, subscription: TestApp::Greeted
      field :slow, subscription: slow
    end
    schema = Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      subscription root
      use GraphQL::Transport::Subscriptions, broker: broker
    end
    socket = acknowledged(schema: schema)
    subscribe(socket, "1", "subscription { greeted { greeting } }")
    expect(socket.receive).to include("id" => "1", "type" => "next")
    subscribe(socket, "2", "subscription { slow { greeting } }")
    settle(socket)
    socket.disconnect
    sessions.last.last.wait
    expect(schema.subscriptions.topic_count).to eq(0)
  end

  it "skips subscribers that delivering the same event to others has ended" do
    ended = instance_double(GraphQL::Transport::Operation, bind_subscription: true, unbind_subscription: nil)
    first = instance_double(GraphQL::Transport::Operation, bind_subscription: true)
    ids = [[first, "title"], [ended, "id"]].map do |session, field|
      schema.execute("subscription { postUpdated(id: \"1\") { post { #{field} } } }",
                     context: { transport: { session: session, operation_id: "1" } }).context[:subscription_id]
    end
    allow(first).to receive(:deliver) { schema.subscriptions.delete_subscription(ids.last) }
    allow(Console).to receive(:error)
    schema.subscriptions.trigger(:post_updated, { id: "1" }, { "id" => "1", "title" => "t" })
    expect(first).to have_received(:deliver).once
    expect(Console).not_to have_received(:error)
  end
end

# frozen_string_literal: true

RSpec.describe GraphQL::Transport::WebSocket::Session, :async do
  include SessionHelpers

  def post_result(id, post_id, title, viewer)
    post = { "id" => post_id, "title" => title, "viewer" => viewer }
    { "id" => id, "type" => "next", "payload" => { "data" => { "postUpdated" => { "post" => post } } } }
  end

  describe "§8.1 connection_init" do
    it "acknowledges the first one and passes the on_connect context to operations" do
      socket = acknowledged(user: "alice")
      subscribe(socket, "1", "{ viewer }")
      expect(socket.receive).to eq("id" => "1", "type" => "next", "payload" => { "data" => { "viewer" => "alice" } })
    end

    it "closes with 4403 when on_connect returns false" do
      socket = start
      socket.send_json(type: "connection_init", payload: { reject: true })
      expect(socket.receive).to eq("close" => [4403, "Forbidden"])
    end

    it "closes with 4429 on the second one" do
      socket = acknowledged
      socket.send_json(type: "connection_init")
      expect(socket.receive).to eq("close" => [4429, "Too many initialisation requests"])
    end
  end

  describe "§8.1 ping and pong" do
    it "answers ping with pong, echoing the payload" do
      socket = start
      socket.send_json(type: "ping", payload: { "n" => 1 })
      expect(socket.receive).to eq("type" => "pong", "payload" => { "n" => 1 })
    end

    it "does not answer pong" do
      socket = acknowledged
      socket.send_json(type: "pong")
      expect(socket.silent?).to be(true)
    end
  end

  describe "§8.1 subscribe" do
    it "closes with 4401 before connection_ack" do
      socket = start
      subscribe(socket, "1", "{ ping }")
      expect(socket.receive).to eq("close" => [4401, "Unauthorized"])
    end

    it "closes with 4409 when the id is running" do
      socket = acknowledged
      subscribe_post(socket, "dup", "1")
      subscribe_post(socket, "dup", "1")
      expect(socket.receive).to eq("close" => [4409, "Subscriber for dup already exists"])
    end

    it "takes an id again once its operation has ended, whatever ended it" do
      socket = acknowledged
      subscribe(socket, "1", "{ ping }")
      expect(Array.new(2) { socket.receive["type"] }).to eq(%w[next complete])
      subscribe(socket, "1", "{ nope }")
      expect(socket.receive["type"]).to eq("error")
      subscribe(socket, "1", "{ ping }")
      expect(Array.new(2) { socket.receive["type"] }).to eq(%w[next complete])
    end

    it "closes with 4400 when the payload has no query string, or the id is empty or not text" do
      [["1", { variables: {} }], ["", { query: "{ ping }" }], [1, { query: "{ ping }" }]].each do |id, payload|
        socket = acknowledged
        socket.send_json(id: id, type: "subscribe", payload: payload)
        expect(socket.receive).to eq("close" => [4400, "Invalid message"])
      end
    end

    it "sends next and complete for a query" do
      socket = acknowledged
      subscribe(socket, "1", "{ ping }")
      expect(socket.receive).to eq("id" => "1", "type" => "next", "payload" => { "data" => { "ping" => "pong" } })
      expect(socket.receive).to eq("id" => "1", "type" => "complete")
    end

    it "sends next and complete for a mutation with variables" do
      socket = acknowledged
      subscribe(socket, "1", "mutation($t: String!) { echo(text: $t) }", variables: { t: "hi" })
      expect(socket.receive).to eq("id" => "1", "type" => "next", "payload" => { "data" => { "echo" => "hi" } })
      expect(socket.receive).to eq("id" => "1", "type" => "complete")
    end

    it "sends a validation error as an error message" do
      socket = acknowledged
      subscribe(socket, "1", "{ nope }")
      message = socket.receive
      expect(message).to include("id" => "1", "type" => "error")
      expect(message["payload"].first["message"]).to eq("Field 'nope' doesn't exist on type 'Query'")
    end

    it "keeps a subscription without sending its empty initial result, then delivers events of its topic" do
      socket = acknowledged
      subscribe_post(socket, "1", "8.1-a")
      settle(socket)
      expect(socket.silent?).to be(true)
      trigger("8.1-other", "ignored")
      trigger("8.1-a", "hello")
      expect(socket.receive).to eq(post_result("1", "8.1-a", "hello", "alice"))
    end

    it "runs operations in child tasks so a slow query does not hold back others" do
      socket = acknowledged
      subscribe(socket, "slow", "{ slow(seconds: 0.3) }")
      subscribe(socket, "fast", "{ ping }")
      expect(socket.receive["id"]).to eq("fast")
    end

    it "sends next with the errors, then complete, when a subscription fails before it is registered" do
      socket = acknowledged
      subscribe(socket, "1", "subscription { forbidden { post { id } } }")
      message = socket.receive
      expect(message).to include("id" => "1", "type" => "next")
      expect(message.dig("payload", "errors", 0, "message")).to eq("not allowed")
      expect(socket.receive).to eq("id" => "1", "type" => "complete")
    end

    it "sends the initial value when the subscription's subscribe returns one" do
      socket = acknowledged
      subscribe(socket, "1", "subscription { greeted { greeting } }")
      expect(socket.receive).to eq("id" => "1", "type" => "next",
                                   "payload" => { "data" => { "greeted" => { "greeting" => "hello" } } })
    end
  end

  describe "§8.1 complete" do
    it "stops a running query without sending its result" do
      socket = acknowledged
      subscribe(socket, "slow", "{ slow(seconds: 0.2) }")
      socket.send_json(id: "slow", type: "complete")
      expect { expect(socket.silent?(timeout: 0.5)).to be(true) }.not_to(change { TestApp::QueryType.slow_finished })
    end

    it "deletes a subscription, so later events are not executed" do
      socket = acknowledged
      subscribe_post(socket, "1", "8.1-complete")
      socket.send_json(id: "1", type: "complete")
      settle(socket)
      expect { trigger("8.1-complete", "late") }.not_to(change { TestApp::PostUpdated.updates })
      expect(socket.silent?).to be(true)
    end

    it "ignores an unknown id" do
      socket = acknowledged
      socket.send_json(id: "unknown", type: "complete")
      socket.send_json(type: "ping")
      expect(socket.receive).to eq("type" => "pong")
    end
  end

  describe "§8.1 invalid messages close with 4400" do
    {
      "an unknown type" => Protocol::WebSocket::TextMessage.new('{"type":"start"}'),
      "text that is not JSON" => Protocol::WebSocket::TextMessage.new("nope"),
      "JSON that is not an object" => Protocol::WebSocket::TextMessage.new("[1]"),
      "a binary frame" => Protocol::WebSocket::BinaryMessage.new('{"type":"ping"}')
    }.each do |label, frame|
      it label do
        socket = start
        socket.send_frame(frame)
        expect(socket.receive["close"].first).to eq(4400)
      end
    end
  end

  describe "§8.2 close codes not covered above" do
    it "4408 when connection_init does not arrive in time" do
      socket = start(connection_init_timeout: 0.1)
      expect(socket.receive).to eq("close" => [4408, "Connection initialisation timeout"])
    end

    context "when on_connect takes longer than connection_init_timeout" do
      let(:options) { { connection_init_timeout: 0.1, on_connect: ->(_payload, _request) { sleep(0.2) && {} } } }

      it "acknowledges, because connection_init arrived in time" do
        socket = start(**options)
        socket.send_json(type: "connection_init")
        expect(socket.receive).to eq("type" => "connection_ack")
      end

      it "4429 when a second connection_init arrives meanwhile" do
        socket = start(**options)
        2.times { socket.send_json(type: "connection_init") }
        expect(socket.receive).to eq("type" => "connection_ack")
        expect(socket.receive).to eq("close" => [4429, "Too many initialisation requests"])
      end
    end

    it "4500 when a resolver raises a Ruby exception" do
      socket = acknowledged
      subscribe(socket, "1", "{ boom }")
      expect(socket.receive).to eq("close" => [4500, "Internal server error"])
    end

    it "4500 when on_connect raises" do
      socket = start(on_connect: ->(*) { raise "boom" })
      socket.send_json(type: "connection_init")
      expect(socket.receive).to eq("close" => [4500, "Internal server error"])
    end

    it "1013 when more than max_outbox messages wait, which are not sent" do
      socket = acknowledged(max_outbox: 2)
      subscribe_post(socket, "1", "8.2-1013", "post { title }")
      settle(socket)
      network = Thread::Queue.new
      socket.define_singleton_method(:drain) { network.pop }
      trigger("8.2-1013", "taken by the network")
      expect(socket.receive["type"]).to eq("next")
      2.times { trigger("8.2-1013", "waits") }
      expect(GraphQL::Transport.stats).to include(operations: 1, max_outbox_size: 2)
      trigger("8.2-1013", "too much")
      network.close
      expect(socket.receive).to eq("close" => [1013, "Try again later"])
    end

    it "1000 when the client leaves, without a complete for what it had subscribed to" do
      socket = acknowledged
      subscribe_post(socket, "1", "8.2-1000")
      settle(socket)
      socket.disconnect
      expect(socket.receive).to eq("close" => [1000, "Normal Closure"])
    end

    it "1001 when the server stops while on_connect runs, after which nothing runs any more" do
      connecting = Thread::Queue.new
      stopped = Thread::Queue.new
      socket = start(on_connect: ->(*) { (connecting << true) && stopped.pop && {} })
      socket.send_json(type: "connection_init")
      connecting.pop
      GraphQL::Transport::Stats.sessions.each(&:shut_down)
      stopped << true
      expect(socket.receive).to eq("close" => [1001, "Going away"])
      subscribe(socket, "1", "{ slow(seconds: 0) }")
      socket.disconnect
      expect { sessions.last.last.wait }.not_to(change { TestApp::QueryType.slow_finished })
    end

    # After the text and these ids, the 123 bytes that a close frame can hold end within a character and after one.
    %w[a aa].each do |id|
      it "cuts a reason that a close frame cannot hold, with the id #{id}ééé..." do
        socket = acknowledged
        2.times { subscribe(socket, "#{id}#{"é" * 100}", "{ slow(seconds: 1) }") }
        expect(socket.receive["close"]).to eq([4409, "Subscriber for #{id}#{"é" * 53}"])
      end
    end
  end

  describe "§7 event delivery" do
    it "builds a result per subscriber with each subscriber's context" do
      alice = acknowledged(user: "alice")
      bob = acknowledged(user: "bob")
      subscribe_post(alice, "1", "7-context")
      subscribe_post(bob, "9", "7-context")
      settle(alice, bob)
      trigger("7-context", "hello")
      expect(alice.receive).to eq(post_result("1", "7-context", "hello", "alice"))
      expect(bob.receive).to eq(post_result("9", "7-context", "hello", "bob"))
    end

    it "executes a broadcastable subscription once for all its subscribers" do
      sockets = [acknowledged, acknowledged]
      sockets.each { |socket| subscribe_post(socket, "1", "7-broadcast", "post { title }") }
      settle(*sockets)
      expect { trigger("7-broadcast", "shared") }.to change { TestApp::PostUpdated.updates }.by(1)
      sockets.each do |socket|
        expect(socket.receive.dig("payload", "data", "postUpdated", "post", "title")).to eq("shared")
      end
    end

    it "sends next and complete when the subscription unsubscribes with a final value" do
      socket = acknowledged
      subscribe_post(socket, "1", "7-final")
      settle(socket)
      trigger("7-final", "final")
      expect(socket.receive).to eq(post_result("1", "7-final", "final", "alice"))
      expect(socket.receive).to eq("id" => "1", "type" => "complete")
      expect { trigger("7-final", "after") }.not_to(change { TestApp::PostUpdated.updates })
    end

    it "sends complete only when the subscription unsubscribes without a value" do
      socket = acknowledged
      subscribe_post(socket, "1", "7-stop")
      settle(socket)
      trigger("7-stop", "stop")
      expect(socket.receive).to eq("id" => "1", "type" => "complete")
      subscribe(socket, "1", "{ ping }")
      expect(socket.receive["type"]).to eq("next")
    end

    it "deletes the subscriptions of a closed connection" do
      socket = acknowledged
      subscribe_post(socket, "1", "7-disconnect")
      settle(socket)
      socket.disconnect
      sessions.last.last.wait
      expect { trigger("7-disconnect", "gone") }.not_to(change { TestApp::PostUpdated.updates })
    end
  end

  describe "§9.1 revalidation" do
    it "closes with 4403 once on_revalidate returns false for the connection's context" do
      seen = []
      socket = acknowledged(revalidate_every: 0.05, on_revalidate: ->(context) { (seen << context).size < 3 })
      expect(socket.receive).to eq("close" => [4403, "Forbidden"])
      expect(seen).to eq([{ user: "alice" }] * 3)
    end

    it "may reload the user, which the updates of open subscriptions then see" do
      on_revalidate = ->(context) { context[:user].replace("renamed") }
      socket = acknowledged(user: +"alice", revalidate_every: 0.05, on_revalidate: on_revalidate)
      subscribe_post(socket, "1", "9-reload")
      settle(socket)
      sleep 0.1
      trigger("9-reload", "x")
      expect(socket.receive.dig("payload", "data", "postUpdated", "post", "viewer")).to eq("renamed")
    end

    it "checks for the first time after revalidate_every" do
      calls = Thread::Queue.new
      options = { on_revalidate: ->(context) { calls << context } }
      settle(acknowledged(revalidate_every: 60, **options))
      expect(calls).to be_empty
      acknowledged(revalidate_every: 0.05, **options)
      expect(calls.pop(timeout: 5)).to eq({ user: "alice" })
    end

    it "does not start another check while one is still running, and keeps answering meanwhile" do
      calls = 0
      on_revalidate = lambda do |_context|
        calls += 1
        sleep 0.3
      end
      socket = acknowledged(revalidate_every: 0.05, on_revalidate: on_revalidate)
      sleep 0.2
      settle(socket)
      expect(calls).to eq(1)
    end

    it "closes with 4500 when on_revalidate raises" do
      socket = acknowledged(revalidate_every: 0.05, on_revalidate: ->(_context) { raise "database down" })
      expect(socket.receive).to eq("close" => [4500, "Internal server error"])
    end
  end

  describe "§9.3 limits" do
    it "answers a subscribe over max_operations_per_connection with an error" do
      socket = acknowledged(max_operations_per_connection: 1)
      subscribe_post(socket, "1", "9.3-ops")
      subscribe_post(socket, "2", "9.3-ops")
      expect(socket.receive).to eq("id" => "2", "type" => "error",
                                   "payload" => [{ "message" => "Too many operations" }])
    end

    it "answers an operation type outside allowed_operations with an error" do
      [%i[subscription], %i[mutation subscription]].each do |allowed|
        socket = acknowledged(allowed_operations: allowed)
        subscribe(socket, "1", "{ ping }")
        expect(socket.receive).to eq("id" => "1", "type" => "error",
                                     "payload" => [{ "message" => "query operations are not allowed" }])
      end
    end
  end

  describe "closing handshake" do
    it "keeps reading until the client answers the close frame, but does nothing more" do
      connects = 0
      socket = start(on_connect: ->(*) { connects += 1 })
      subscribe(socket, "1", "{ ping }")
      expect(socket.receive).to eq("close" => [4401, "Unauthorized"])
      socket.send_json(type: "connection_init")
      expect(socket.silent?).to be(true)
      expect(connects).to eq(0)
      expect(socket.closed?).to be(false)
    end

    it "drops a client that does not answer the close frame within CLOSE_TIMEOUT" do
      stub_const("#{described_class}::CLOSE_TIMEOUT", 0.1)
      socket = start
      subscribe(socket, "1", "{ ping }")
      socket.receive
      sessions.last.last.wait
      expect(socket.dropped_with).to eq([4401, "Unauthorized"])
    end

    it "drops it although the network takes nothing any more, which holds the lock of the stream" do
      stub_const("#{described_class}::CLOSE_TIMEOUT", 0.1)
      socket = acknowledged
      lock = Thread::Mutex.new
      socket.define_singleton_method(:drain) { lock.synchronize { sleep } }
      socket.define_singleton_method(:close) { |*reason| lock.synchronize { super(*reason) } }
      socket.send_json(type: "ping")
      socket.receive
      socket.send_json(type: "connection_init")
      Async::Task.current.with_timeout(4) { sessions.last.last.wait }
      expect(socket.dropped_with).to eq([4429, "Too many initialisation requests"])
    end

    it "ends within CLOSE_TIMEOUT also when the client left while the network takes nothing" do
      stub_const("#{described_class}::CLOSE_TIMEOUT", 0.1)
      gone = Thread::Queue.new
      socket = acknowledged(on_disconnect: ->(context) { gone << context })
      socket.define_singleton_method(:drain) { sleep }
      socket.send_json(type: "ping")
      socket.receive
      socket.disconnect
      expect(gone.pop(timeout: 4)).to be_a(Hash)
      sessions.last.last.wait
    end

    it "leaves nothing running that waits for CLOSE_TIMEOUT once the client has gone", async: false do
      stub_const("#{described_class}::CLOSE_TIMEOUT", 60)
      server = Thread.new { Sync { acknowledged.disconnect } }
      expect(server.join(10)).to be(server)
    end

    it "stops the operations before it waits for the broker to release the subscriptions" do
      unsubscribed = Thread::Queue.new
      finished = false
      broker = GraphQL::Transport::Broker::Memory.new
      allow(broker).to receive(:unsubscribe).and_wrap_original do |original, channel|
        original.call(channel)
        unsubscribed.close
        Async::Task.current.yield
      end
      query = Class.new(GraphQL::Schema::Object) do
        graphql_name "Query"
        field :until_unsubscribed, GraphQL::Types::Boolean
      end
      query.define_method(:until_unsubscribed) do
        unsubscribed.pop
        finished = true
      end
      schema = Class.new(GraphQL::Schema) do
        query query
        subscription TestApp::SubscriptionType
        use GraphQL::Transport::Subscriptions, broker: broker
      end
      socket = acknowledged(schema: schema)
      subscribe(socket, "1", "{ untilUnsubscribed }")
      subscribe_post(socket, "2", "1")
      settle(socket)
      socket.disconnect
      sessions.last.last.wait
      expect([unsubscribed.closed?, finished]).to eq([true, false])
      expect(socket.receive).to eq("close" => [1000, "Normal Closure"]) # and nothing about the operations
    end
  end

  it "releases everything when the socket fails again while the session ends" do
    config = GraphQL::Transport::WebSocket::Config.new(schema: TestApp::Schema, allowed_origins: :any)
    socket = FakeSocket.new
    fiber = nil
    counts = -> { [GraphQL::Transport.stats[:connections], TestApp::Schema.subscriptions.topic_count] }
    before = counts.call
    task = Async do
      fiber = Fiber.current
      GraphQL::Transport::WebSocket::Session.new(socket, nil, config).run
    end
    socket.send_json(type: "connection_init")
    socket.receive
    subscribe(socket, "0", "{ slow(seconds: 60) }")
    subscribe_post(socket, "1", "failing-socket")
    settle(socket)
    def socket.drain = sleep(0.1)
    2.times { trigger("failing-socket", "x") }
    socket.disconnect
    sleep 0.01
    Fiber.scheduler.raise(fiber, IOError.new("stream closed in another thread"))
    expect { task.wait }.not_to raise_error
    expect { Async::Task.current.with_timeout(5) { sleep 0.01 until counts.call == before } }.not_to raise_error
  end

  describe "§8.5 keepalive" do
    it "pings after the interval and closes when no pong arrives in time" do
      socket = acknowledged(keepalive: 0.1, pong_timeout: 0.1)
      expect(socket.receive).to eq("type" => "ping")
      expect(socket.receive).to eq("close" => [4408, "Pong timeout"])
    end

    it "drops a client that takes no data for as long as a ping and its pong may take" do
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      socket = acknowledged(keepalive: 0.1, pong_timeout: 0.1)
      def socket.drain = sleep
      sessions.last.last.wait
      expect(socket.dropped_with).to eq([4408, "Pong timeout"])
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start).to be >= 0.1 + 0.2 # the interval, and this time
    end

    # Before the write of the ping returns, so that no pause of the machine can come between the two. Returns the times
    # of the pings.
    def answer_pings(socket)
      times = []
      socket.define_singleton_method(:write) do |text|
        times << Process.clock_gettime(Process::CLOCK_MONOTONIC) if text == '{"type":"ping"}'
        super(text)
        send_json(type: "pong") if text == '{"type":"ping"}'
      end
      times
    end

    it "sends the ping ahead of what is queued, so that a client that takes long to read it can answer" do
      socket = acknowledged(keepalive: 0.05, pong_timeout: 0)
      subscribe_post(socket, "1", "8.5-slow", "post { id }")
      Async::Task.current.yield until TestApp::Schema.subscriptions.topic_count == 1
      network = Thread::Queue.new
      socket.define_singleton_method(:drain) { network.pop }
      4.times { trigger("8.5-slow", "flood") }
      sleep 0.06
      network.close
      types = []
      types << socket.receive["type"] until types.count("next") == 4
      expect(types).to include("ping")
    end

    it "keeps the connection while the client answers with pong" do
      socket = acknowledged(keepalive: 0.1, pong_timeout: 0.1)
      answer_pings(socket)
      3.times { expect(socket.receive).to eq("type" => "ping") }
    end

    { "after the pong was due" => 0.1, "after the last one when no pong is expected" => 0 }.each do |label, timeout|
      it "pings again #{label}, once the interval is over" do
        socket = acknowledged(keepalive: 0.2, pong_timeout: timeout)
        times = answer_pings(socket)
        2.times { expect(socket.receive).to eq("type" => "ping") }
        expect(times[1] - times[0]).to be >= 0.2 + timeout
      end
    end

    it "goes on when a timer was due already before the network had taken a ping" do
      calls = 0
      socket = acknowledged(keepalive: 0.05, pong_timeout: 0, revalidate_every: 0.1,
                            on_revalidate: ->(_context) { calls += 1 })
      def socket.drain = sleep(0.2)
      3.times { expect(socket.receive).to eq("type" => "ping") }
      expect(calls).to be_positive
    end
  end

  # The network reset it, for example because the client's process died with messages unread.
  %i[read write].each do |operation|
    it "ends quietly when a #{operation} finds the connection reset" do
      socket = acknowledged
      subscribe_post(socket, "1", "1")
      settle(socket)
      socket.define_singleton_method(operation) { |*| raise Protocol::HTTP::RemoteError, "Remote connection closed" }
      trigger("1", "a")
      socket.send_json(type: "ping")
      socket.disconnect if operation == :write
      expect { sessions.first.last.wait }.not_to raise_error
      expect(TestApp::Schema.subscriptions.topic_count).to eq(0)
    end
  end
end

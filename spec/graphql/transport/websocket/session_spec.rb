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

    it "1013 when the outbox overflows" do
      socket = acknowledged(max_outbox: 2)
      subscribe_post(socket, "1", "8.2-1013", "post { id }")
      settle(socket)
      def socket.drain = sleep(0.1)
      10.times { trigger("8.2-1013", "flood") }
      messages = [socket.receive]
      messages << socket.receive until messages.last.key?("close")
      expect(messages.last).to eq("close" => [1013, "Try again later"])
      expect(messages.size).to be_between(2, 5)
    end

    it "cuts a reason that a close frame cannot hold" do
      socket = acknowledged
      2.times { subscribe(socket, "a#{"é" * 100}", "{ slow(seconds: 1) }") }
      code, reason = socket.receive["close"]
      expect([code, reason]).to eq([4409, "Subscriber for a#{"é" * 53}"])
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
      socket = acknowledged(allowed_operations: %i[subscription])
      subscribe(socket, "1", "{ ping }")
      expect(socket.receive).to eq("id" => "1", "type" => "error",
                                   "payload" => [{ "message" => "query operations are not allowed" }])
    end
  end

  describe "closing handshake" do
    it "keeps reading until the client answers the close frame" do
      socket = start
      subscribe(socket, "1", "{ ping }")
      expect(socket.receive).to eq("close" => [4401, "Unauthorized"])
      socket.send_json(type: "connection_init")
      expect(socket.silent?).to be(true)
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
    sleep 0.2
    expect(counts.call).to eq(before)
  end

  describe "§8.5 keepalive" do
    it "pings after the interval and closes when no pong arrives in time" do
      socket = acknowledged(keepalive: 0.1, pong_timeout: 0.1)
      expect(socket.receive).to eq("type" => "ping")
      expect(socket.receive).to eq("close" => [4408, "Pong timeout"])
    end

    it "drops a client that takes no data for as long as a ping and its pong may take" do
      socket = acknowledged(keepalive: 0.1, pong_timeout: 0.1)
      def socket.drain = sleep
      sessions.last.last.wait
      expect(socket.dropped_with).to eq([4408, "Pong timeout"])
    end

    it "keeps a client that answers pings but takes long to read what is queued" do
      socket = acknowledged(keepalive: 0.1, pong_timeout: 0.1)
      subscribe_post(socket, "1", "8.5-slow", "post { id }")
      settle(socket)
      def socket.drain = sleep(0.02)
      30.times { trigger("8.5-slow", "flood") }
      events = 0
      while events < 30
        message = socket.receive
        message["type"] == "ping" ? socket.send_json(type: "pong") : events += 1
        expect(message).not_to have_key("close")
      end
    end

    it "keeps the connection while the client answers with pong" do
      socket = acknowledged(keepalive: 0.1, pong_timeout: 0.1)
      2.times do
        expect(socket.receive).to eq("type" => "ping")
        socket.send_json(type: "pong")
      end
      expect(socket.receive).to eq("type" => "ping")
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

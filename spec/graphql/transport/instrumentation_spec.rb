# frozen_string_literal: true

RSpec.describe GraphQL::Transport::Instrumentation, :async do
  include SessionHelpers

  def capture(&block)
    events = []
    callback = ->(name, _start, _finish, _id, payload) { events << [name, payload] }
    ActiveSupport::Notifications.subscribed(callback, /\.graphql_transport\z/, &block)
    events
  end

  it "publishes connect, operation, deliver and disconnect events" do
    events = capture do
      socket = acknowledged
      subscribe(socket, "1", "subscription { postUpdated(id: \"instrumented\") { post { title } } }",
                operationName: nil)
      settle(socket)
      trigger("instrumented", "hello")
      socket.receive
      socket.disconnect
      sessions.last.last.wait
    end

    expect(events.to_h { |name, payload| [name, payload] }).to include(
      "connect.graphql_transport" => { transport: :websocket, accepted: true },
      "operation.graphql_transport" => { operation_name: nil, operation_type: "subscription", errors: 0 },
      "deliver.graphql_transport" => { topic: ":postUpdated:id:instrumented", count: 1, failed: 0 },
      "disconnect.graphql_transport" => { transport: :websocket, code: nil, duration: be_between(0, 60) }
    )
  end

  describe "the code of a disconnect" do
    def code
      events = capture do
        yield
        sessions.last.last.wait
      end
      events.last.last[:code]
    end

    it "is the one with which the server closed first" do
      first = code do
        socket = start
        subscribe(socket, "1", "{ ping }")
        socket.receive
        GraphQL::Transport::Stats.sessions.each(&:shut_down)
        socket.disconnect
      end
      expect(first).to eq(4401)
    end

    it "tells of a client that took nothing" do
      dead = code { acknowledged(keepalive: 0.05, pong_timeout: 0.05).define_singleton_method(:drain) { sleep } }
      expect(dead).to eq(4408)
    end
  end

  it "does without ActiveSupport::Notifications" do
    hide_const("ActiveSupport::Notifications")
    socket = acknowledged
    subscribe(socket, "1", "{ ping }")
    expect(socket.receive["payload"]).to eq({ "data" => { "ping" => "pong" } })
    socket.disconnect
    sessions.last.last.wait
    expect(GraphQL::Transport.stats[:connections]).to eq(0)
  end

  it "publishes one event for the operations of a batch" do
    app = GraphQL::Transport::HTTP::App.new(schema: TestApp::Schema, allowed_origins: :any, max_batch_size: 3)
    batch = [{ query: "query A { ping }" }, { query: "{ nope" }, { query: "{ ping }", operationName: "Lost" }]
    events = capture do
      app.call(Rack::MockRequest.env_for("/", method: "POST", input: JSON.generate(batch),
                                              "CONTENT_TYPE" => "application/json"))
    end
    expect(events).to eq([["batch.graphql_transport",
                           { operations: [{ operation_name: "A", operation_type: "query", errors: 0 },
                                          { operation_name: nil, operation_type: nil, errors: 1 },
                                          { operation_name: "Lost", operation_type: nil, errors: 1 }] }]])
  end

  it "names an operation although the request does not, and counts its errors" do
    app = GraphQL::Transport::HTTP::App.new(schema: TestApp::Schema, allowed_origins: :any)
    events = capture do
      ["query Named { ping }", "query Wrong { nope }"].each do |query|
        app.call(Rack::MockRequest.env_for("/", method: "POST", input: JSON.generate(query: query),
                                                "CONTENT_TYPE" => "application/json"))
      end
    end
    expect(events.map(&:last)).to eq([{ operation_name: "Named", operation_type: "query", errors: 0 },
                                      { operation_name: "Wrong", operation_type: "query", errors: 1 }])
  end

  describe "with SSE" do
    def sse(accepted: true, **)
      GraphQL::Transport::SSE::App.new(schema: TestApp::Schema, allowed_origins: :any,
                                       on_connect: ->(*) { accepted && {} }, **)
    end

    def env(method, path = "/graphql", **)
      Rack::MockRequest.env_for(path, method: method, "CONTENT_TYPE" => "application/json",
                                      "HTTP_ACCEPT" => "text/event-stream", **)
    end

    def connections(&) = capture(&).select { |name, _| name.start_with?("connect.", "disconnect.") }

    connected = ["connect.graphql_transport", { transport: :sse, accepted: true }]
    duration = ->(seconds) { seconds.between?(0, 60) }
    disconnected = ["disconnect.graphql_transport", { transport: :sse, duration: duration, reason: nil }]

    it "publishes connect and one disconnect for a request" do
      events = connections do
        body = sse.call(env("POST", input: JSON.generate(query: "{ ping }"))).last
        body.each.to_a
        2.times { body.close }
      end
      expect(events).to match([connected, disconnected])
    end

    it "publishes them for a reserved stream, and none for its operations" do
      events = connections do
        app = sse(single_connection: true)
        path = "/graphql?token=#{app.call(env("PUT")).last.first}"
        body = app.call(env("GET", path)).last
        app.call(env("POST", path, input: JSON.generate(query: "{ ping }", extensions: { operationId: "1" })))
        body.close
      end
      expect(events).to match([connected, disconnected])
    end

    it "tells why the server cut a response off" do
      events = connections do
        body = sse(max_outbox: 0).call(env("POST",
                                           input: JSON.generate(query: "subscription { greeted { greeting } }"))).last
        expect { body.read }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted)
      end
      expect(events.last.last).to include(reason: "the client reads too slowly")
    end

    it "publishes only connect for a refused request" do
      events = connections { sse(accepted: false).call(env("POST", input: JSON.generate(query: "{ ping }"))) }
      expect(events).to eq([["connect.graphql_transport", { transport: :sse, accepted: false }]])
    end
  end

  it "reports a rejected connection" do
    events = capture do
      socket = start
      socket.send_json(type: "connection_init", payload: { reject: true })
      socket.receive
    end
    expect(events).to include(["connect.graphql_transport", { transport: :websocket, accepted: false }])
  end
end

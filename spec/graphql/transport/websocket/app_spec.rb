# frozen_string_literal: true

require "async/http/endpoint"
require "async/websocket/client"
require "falcon"

RSpec.describe GraphQL::Transport::WebSocket::App do
  def call(origin: nil, allowed_origins: ["https://app.example"])
    env = Rack::MockRequest.env_for("/graphql", "HTTP_ORIGIN" => origin)
    described_class.new(schema: TestApp::Schema, allowed_origins: allowed_origins).call(env)
  end

  it "refuses an Origin outside allowed_origins with HTTP 403" do
    expect(call(origin: "https://evil.example").first).to eq(403)
  end

  it "accepts allowed origins, any origin with :any, and requests without an Origin" do
    statuses = [
      call(origin: "https://app.example"),
      call(origin: "https://evil.example", allowed_origins: :any),
      call(origin: nil)
    ].map(&:first)
    expect(statuses).to eq([426, 426, 426])
  end

  it "returns a fresh response each time, which Rack middleware may modify" do
    response = call(origin: "https://evil.example")
    response[1]["x-added-by-middleware"] = "1"
    response[0] = 418
    expect(call(origin: "https://evil.example"))
      .to eq([403, { "content-type" => "text/plain" }, ["This Origin is not in allowed_origins"]])
  end

  it "names the server it needs when another one runs it" do
    env = Rack::MockRequest.env_for("/graphql", "HTTP_UPGRADE" => "websocket", "HTTP_CONNECTION" => "Upgrade",
                                                "HTTP_SEC_WEBSOCKET_PROTOCOL" => "graphql-transport-ws",
                                                "rack.protocol" => ["websocket"])
    expect { described_class.new(schema: TestApp::Schema, allowed_origins: :any).call(env) }
      .to raise_error(GraphQL::Error, /needs Falcon/)
  end

  it "requires on_revalidate with revalidate_every" do
    expect { described_class.new(schema: TestApp::Schema, allowed_origins: :any, revalidate_every: 60) }
      .to raise_error(ArgumentError, /on_revalidate/)
  end

  it "rejects unknown options" do
    expect { described_class.new(schema: TestApp::Schema, allowed_origins: :any, keep_alive: 1) }
      .to raise_error(ArgumentError, /keep_alive/)
  end

  describe "in Falcon", :async do
    let(:options) { {} }

    # Yields the client's side of a WebSocket.
    def connect(protocols: ["graphql-transport-ws"], headers: {}, &)
      bound = IO::Endpoint.tcp("127.0.0.1", 0).bound
      url = "http://127.0.0.1:#{bound.sockets.first.local_address.ip_port}/graphql"
      app = described_class.new(schema: TestApp::Schema, allowed_origins: :any, **options)
      server = Falcon::Server.new(Falcon::Server.rack_middleware(app), Async::HTTP::Endpoint.parse(url, bound))
      running = Async { server.run }
      Async::WebSocket::Client.connect(Async::HTTP::Endpoint.parse(url), protocols: protocols, headers: headers, &)
    ensure
      running&.stop
      bound&.close
    end

    def send_json(socket, message)
      Protocol::WebSocket::TextMessage.generate(message).send(socket)
      socket.flush
    end

    def receive(socket) = JSON.parse(socket.read.buffer)

    def closing(socket)
      expect { loop { socket.read or break } }.to raise_error(Protocol::WebSocket::ClosedError) do |error|
        yield [error.code, error.message]
      end
    end

    it "runs a session, whose on_connect gets the request, until the client leaves" do
      options[:on_connect] = ->(payload, request) { { user: [payload["user"], request.get_header("HTTP_X_FROM")] } }
      gone = Thread::Queue.new
      options[:on_disconnect] = ->(context) { gone << context }
      connect(headers: { "x-from" => "proxy" }) do |socket|
        expect(socket.protocol).to eq("graphql-transport-ws")
        send_json(socket, { type: "connection_init", payload: { user: "alice" } })
        expect(receive(socket)).to eq("type" => "connection_ack")
        send_json(socket, { id: "1", type: "subscribe", payload: { query: "{ viewer }" } })
        expect(receive(socket)).to include("payload" => { "data" => { "viewer" => '["alice", "proxy"]' } })
      end
      expect(gone.pop(timeout: 5)).to eq({ user: %w[alice proxy] })
    end

    it "closes a client without the subprotocol with 4406" do
      [[], ["graphql-ws"]].each do |protocols|
        connect(protocols: protocols) do |socket|
          expect(socket.protocol).to be_nil
          closing(socket) { |close| expect(close).to eq([4406, "Subprotocol not acceptable"]) }
        end
      end
    end

    it "sends a close frame also when the server does not wait until the broker has released the subscriptions" do
      requests = Thread::Queue.new
      options[:on_connect] = ->(*) { {}.tap { requests << Async::Task.current } }
      released = Thread::Queue.new
      broker = GraphQL::Transport::Broker::Memory.new
      broker.define_singleton_method(:unsubscribe) { |_channel| released.pop }
      options[:schema] = Class.new(TestApp::Schema) { use GraphQL::Transport::Subscriptions, broker: broker }
      connect do |socket|
        send_json(socket, { type: "connection_init" })
        send_json(socket, { id: "1", type: "subscribe", payload: { query: "subscription { greeted { greeting } }" } })
        expect(Array.new(2) { receive(socket)["type"] }).to eq(%w[connection_ack next])
        request = requests.pop
        2.times { request.stop }
        expect(Async::Task.current.with_timeout(5) { socket.read }).to be_nil
        expect(socket).to be_closed
      ensure
        released.close
      end
    end

    it "closes the sessions with 1001 before Rails reloads the code" do
      reloader = Class.new(ActiveSupport::Reloader)
      stub_const("Rails", Struct.new(:application).new(Struct.new(:reloader).new(reloader)))
      connect do |socket|
        send_json(socket, { type: "ping" })
        expect(receive(socket)).to eq("type" => "pong")
        reloader.reload!
        closing(socket) { |close| expect(close).to eq([1001, "Going away"]) }
      end
    end
  end
end

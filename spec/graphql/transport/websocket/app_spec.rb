# frozen_string_literal: true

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
end

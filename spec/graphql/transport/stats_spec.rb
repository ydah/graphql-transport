# frozen_string_literal: true

RSpec.describe "GraphQL::Transport.stats", :async do
  include SessionHelpers

  def stats = GraphQL::Transport.stats

  def sse(query)
    app = GraphQL::Transport::SSE::App.new(schema: TestApp::Schema, allowed_origins: :any)
    env = { method: "POST", input: JSON.generate(query: query), "CONTENT_TYPE" => "application/json",
            "HTTP_ACCEPT" => "text/event-stream" }
    app.call(Rack::MockRequest.env_for("/", env)).last
  end

  it "counts what is open and returns to zero when the clients have gone" do
    idle = { connections: 0, operations: 0, topics: 0, max_outbox_size: 0 }
    expect(stats).to eq(idle)

    first = acknowledged
    second = acknowledged
    subscribe_post(first, "1", "stats")
    subscribe_post(first, "2", "stats")
    subscribe_post(second, "1", "stats-other")
    settle(first, second)
    expect(stats).to eq({ connections: 2, operations: 3, topics: 2, max_outbox_size: 0 })

    stream = sse('subscription { postUpdated(id: "stats") { post { title } } }')
    2.times { |i| trigger("stats-only-sse", i.to_s) }
    expect(stats).to eq({ connections: 3, operations: 4, topics: 2, max_outbox_size: 0 })
    2.times { |i| trigger("stats", i.to_s) }
    expect(stats[:max_outbox_size]).to be >= 2

    stream.close
    sessions.each do |socket, task|
      socket.disconnect
      task.wait
    end
    expect(stats).to eq(idle)
  end

  it "counts the topics of every schema" do
    schemas = Array.new(2) do
      Class.new(GraphQL::Schema) do
        query TestApp::QueryType
        subscription TestApp::SubscriptionType
        use GraphQL::Transport::Subscriptions
      end
    end
    sockets = schemas.map { |schema| acknowledged(schema: schema) }
    sockets.each { |socket| subscribe_post(socket, "1", "of-its-own") }
    settle(*sockets)
    expect(stats).to include(topics: 2)
  end
end

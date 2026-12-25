# frozen_string_literal: true

require_relative "schema"

ALLOWED_ORIGIN = "http://allowed.example"

# A line in the server's output, which tells what a server did while it stopped. The sleep stands for a database.
log_disconnect = lambda do |context|
  sleep 0.05
  $stdout.syswrite("disconnected #{context[:user]}\n")
end

app = GraphQL::Transport::WebSocket::App.new(
  schema: TestApp::Schema,
  allowed_origins: [ALLOWED_ORIGIN],
  connection_init_timeout: 5,
  on_disconnect: log_disconnect,
  on_connect: lambda { |payload, _request|
    payload&.dig("reject") ? false : { user: payload&.dig("user") || "anonymous" }
  }
)

sse = GraphQL::Transport::SSE::App.new(
  schema: TestApp::Schema,
  on_disconnect: log_disconnect,
  allowed_origins: [ALLOWED_ORIGIN],
  keepalive: 1,
  on_connect: lambda { |_payload, request|
    user = request.get_header("HTTP_X_USER") || "anonymous"
    user == "reject" ? false : { user: user }
  }
)

http = GraphQL::Transport::HTTP::App.new(
  schema: TestApp::Schema,
  allowed_origins: [ALLOWED_ORIGIN],
  on_connect: ->(_payload, request) { { user: request.get_header("HTTP_X_USER") || "anonymous" } }
)

trigger = lambda do |env|
  params = Rack::Utils.parse_query(env["QUERY_STRING"])
  title = params["title"] + ("x" * Integer(params.fetch("padding", "0")))
  Integer(params.fetch("count", "1")).times do
    TestApp::Schema.subscriptions.trigger(:post_updated, { id: params["id"] },
                                          { "id" => params["id"], "title" => title })
  end
  [200, { "content-type" => "text/plain" }, ["ok"]]
end

# How many subscriptions of this process listen to a post.
subscribers = lambda do |env|
  topic = ":postUpdated:id:#{Rack::Utils.parse_query(env["QUERY_STRING"])["id"]}"
  events = TestApp::Schema.subscriptions.instance_variable_get(:@events)
  [200, { "content-type" => "text/plain" }, [events.fetch(topic, {}).values.sum(&:size).to_s]]
end

sse_single = GraphQL::Transport::SSE::App.new(
  schema: TestApp::Schema,
  allowed_origins: [ALLOWED_ORIGIN],
  keepalive: 1,
  single_connection: true,
  on_connect: lambda { |_payload, request|
    user = request.get_header("HTTP_X_USER") || "anonymous"
    user == "reject" ? false : { user: user }
  }
)

map("/graphql") { run app }
map("/graphql/stream") { run sse }
map("/graphql/single") { run sse_single }
map("/graphql/http") { run http }
map("/subscribers") { run subscribers }
map("/trigger") { run trigger }

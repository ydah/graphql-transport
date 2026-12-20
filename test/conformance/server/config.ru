# frozen_string_literal: true

require_relative "schema"

ALLOWED_ORIGIN = "http://allowed.example"

app = GraphQL::Transport::WebSocket::App.new(
  schema: TestApp::Schema,
  allowed_origins: [ALLOWED_ORIGIN],
  connection_init_timeout: 1,
  on_connect: lambda { |payload, _request|
    payload&.dig("reject") ? false : { user: payload&.dig("user") || "anonymous" }
  }
)

trigger = lambda do |env|
  params = Rack::Utils.parse_query(env["QUERY_STRING"])
  Integer(params.fetch("count", "1")).times do
    TestApp::Schema.subscriptions.trigger(:post_updated, { id: params["id"] },
                                          { "id" => params["id"], "title" => params["title"] })
  end
  [200, { "content-type" => "text/plain" }, ["ok"]]
end

map("/graphql") { run app }
map("/trigger") { run trigger }

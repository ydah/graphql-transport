# frozen_string_literal: true

# Changes the code of a Rails application in development while clients have subscriptions open. The next request has to
# get an answer from the new code, and the subscriptions, which would keep the old one, have to end. SERVER=puma runs it
# in Puma instead of Falcon.
require "json"
require "net/http"
require "timeout"
require "tmpdir"
require "rails"
require "action_controller/railtie"
require "async/http/endpoint"
require "async/websocket/client"
require "falcon"
require "graphql/transport"

ROOT = Dir.mktmpdir("graphql-transport-rails")
at_exit { FileUtils.remove_entry(ROOT) }

def write_schema(version)
  path = File.join(ROOT, "app/graphql/app_schema.rb")
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, <<~RUBY)
    class AppSchema < GraphQL::Schema
      query(Class.new(GraphQL::Schema::Object) do
        graphql_name "Query"
        field :version, Integer, null: false, resolver_method: :current
        def current = #{version}
      end)
      subscription(Class.new(GraphQL::Schema::Object) do
        graphql_name "Subscription"
        field :changed, Integer
      end)
      use GraphQL::Transport::Subscriptions
    end
  RUBY
  time = Time.now - 60 + (version * 10) # Rails compares the times of the files, and ignores one in the future
  File.utime(time, time, path)
end

FileUtils.mkdir_p(File.join(ROOT, "config"))
File.write(File.join(ROOT, "config/routes.rb"), <<~RUBY)
  Rails.application.routes.draw do
    options = { schema: AppSchema, allowed_origins: :any }
    mount GraphQL::Transport::WebSocket::App.new(**options), at: "/ws"
    mount GraphQL::Transport::SSE::App.new(**options), at: "/sse"
    mount GraphQL::Transport::HTTP::App.new(**options), at: "/http"
    slow = ->(*) { sleep(0.5) && {} }
    mount GraphQL::Transport::SSE::App.new(**options, on_connect: slow), at: "/slow"
  end
RUBY
write_schema(0)

class TestApp < Rails::Application
  config.root = ROOT
  config.load_defaults Rails::VERSION::STRING.to_f
  config.eager_load = false
  config.enable_reloading = true
  config.active_support.isolation_level = :fiber
  config.active_support.deprecation = :raise
  config.logger = Logger.new(File::NULL)
  config.hosts.clear
  config.secret_key_base = "test"
end
Rails.env = "development"
Rails.application.initialize!

PORT = Addrinfo.tcp("127.0.0.1", 0).bind { |socket| socket.local_address.ip_port }
SUBSCRIPTION = { query: "subscription { changed }" }.freeze

def post(path, payload, accept, &)
  request = Net::HTTP::Post.new(path, "Content-Type" => "application/json", "Accept" => accept)
  request.body = JSON.generate(payload)
  Net::HTTP.start("127.0.0.1", PORT, read_timeout: 10) { |http| http.request(request, &) }
end

def version = JSON.parse(post("/http", { query: "{ version }" }, "application/json").body).dig("data", "version")

# The operation starts when the next request waits to unload the code, and needs the lock that this one waits for.
def reload_during_a_request
  slow = Thread.new { post("/slow", { query: "{ version }" }, "text/event-stream").body }
  sleep 0.25
  write_schema(3)
  raise "the new code should answer 3" unless version == 3
  raise "the request that was running should get an answer" unless slow.value.include?('"version":')
end

def subscribe_over_sse
  post("/sse", SUBSCRIPTION, "text/event-stream", &:read_body)
rescue EOFError
  nil # cut off, as it should be
end

def subscribe_over_websocket
  endpoint = Async::HTTP::Endpoint.parse("http://127.0.0.1:#{PORT}/ws")
  Sync do
    Async::WebSocket::Client.connect(endpoint, protocols: ["graphql-transport-ws"]) do |socket|
      [{ type: "connection_init" }, { id: "1", type: "subscribe", payload: SUBSCRIPTION }].each do |message|
        socket.write(JSON.generate(message))
        socket.flush
      end
      nil while socket.read
    end
  end
rescue Protocol::WebSocket::ClosedError
  nil # closed with 1001, as it should be
end

if ENV["SERVER"] == "puma"
  require "puma"
  require "puma/server"
  # The two subscriptions would leave no thread for the request that reloads the code, if they kept theirs.
  server = Puma::Server.new(Rails.application, nil, min_threads: 2, max_threads: 2)
  server.add_tcp_listener("127.0.0.1", PORT)
  server.run
else
  Thread.new do
    endpoint = Async::HTTP::Endpoint.parse("http://127.0.0.1:#{PORT}")
    Sync { Falcon::Server.new(Falcon::Server.middleware(Rails.application), endpoint).run }
  end
end

Timeout.timeout(60) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue SystemCallError
    sleep 0.1
    retry
  end
  [1, 2].each do |number|
    clients = %i[subscribe_over_sse subscribe_over_websocket].map { |client| Thread.new { send(client) } }
    sleep 0.05 until GraphQL::Transport.stats[:operations] == 2
    write_schema(number)
    answer = version
    raise "the new code should answer #{number}, got #{answer.inspect}" unless answer == number

    clients.each(&:join)
  end
  reload_during_a_request
end
puts "Rails #{Rails.version}, #{ENV.fetch("SERVER", "falcon")}: the code reloads with open subscriptions"

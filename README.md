# graphql-transport

Serve a [graphql-ruby](https://graphql-ruby.org) schema over the [graphql-transport-ws](https://github.com/enisdenjo/graphql-ws/blob/master/PROTOCOL.md) protocol, so the official `graphql-ws` client and Apollo Client's `GraphQLWsLink` can run queries, mutations and subscriptions against it. The server is pure Ruby on [Falcon](https://github.com/socketry/falcon) and [async-websocket](https://github.com/socketry/async-websocket). Subscriptions use graphql-ruby's own API (`GraphQL::Schema::Subscription`, `trigger`, `broadcast: true`), and events reach every server process through a broker (in-memory or Redis).

## Installation

```ruby
# Gemfile
gem "graphql-transport"
gem "falcon"
gem "redis-client" # only for GraphQL::Transport::Broker::Redis
```

## Usage

Install the subscriptions plugin in the schema and build the Rack endpoint:

```ruby
class AppSchema < GraphQL::Schema
  query Types::QueryType
  subscription Types::SubscriptionType
  use GraphQL::Transport::Subscriptions,
    broadcast: true,
    broker: GraphQL::Transport::Broker::Redis.new(url: ENV.fetch("REDIS_URL"))
end

GRAPHQL_WS = GraphQL::Transport::WebSocket::App.new(
  schema: AppSchema,
  allowed_origins: ["https://app.example.com"],
  on_connect: ->(payload, request) {
    user = User.find_by_api_token(payload&.dig("token"))
    user ? { current_user: user } : false # false closes the connection with 4403
  },
)
```

Mount it with `map("/graphql/ws") { run GRAPHQL_WS }` in `config.ru`, or `mount GRAPHQL_WS, at: "/graphql/ws"` in Rails routes, and run the app with Falcon. Trigger events the graphql-ruby way, from any process that loads the schema, including background jobs without WebSocket connections:

```ruby
AppSchema.subscriptions.trigger(:post_updated, { id: post.id }, post)
```

On the client, use `graphql-ws` (`createClient({ url: "wss://app.example.com/graphql/ws" })`) or Apollo's `GraphQLWsLink`. The legacy `subscriptions-transport-ws` protocol (subprotocol `graphql-ws`) is not supported.

### Options

| Option | Default | Meaning |
|---|---|---|
| `schema:` | required | The GraphQL schema |
| `allowed_origins:` | required | Array of allowed `Origin` values, or `:any`. A mismatching upgrade request gets HTTP 403. Requests without `Origin` (non-browser clients) are accepted |
| `on_connect:` | `->(_payload, _request) { {} }` | Called with the `connection_init` payload and the upgrade request (`Rack::Request`). Return a Hash to use as the base context of every operation on the connection, or `false`/`nil` to close with 4403 |
| `connection_init_timeout:` | `3` | Seconds to wait for `connection_init` before closing with 4408 |
| `keepalive:` | `25` | Seconds between server `ping` messages after `connection_ack`; `0` disables |
| `pong_timeout:` | `10` | Seconds to wait for `pong` after a server `ping` before closing with 4408; `0` disables |
| `max_operations_per_connection:` | `100` | A `subscribe` beyond this gets an `error` message |
| `max_message_bytes:` | `65536` | A larger message closes the connection with 4400 |
| `max_outbox:` | `1000` | Queued outgoing messages per connection; more closes with 1013, which `graphql-ws` retries |
| `allowed_operations:` | `%i[query mutation subscription]` | Other operation types get an `error` message |

Operation context gets `transport: { session:, operation_id: }` merged into the `on_connect` Hash. Limit query cost with the schema's own `max_complexity` and `max_depth`.

### Authenticating with a Rails session cookie

```ruby
on_connect: ->(_payload, request) {
  user_id = ActionDispatch::Request.new(request.env).cookie_jar.encrypted[:user_id]
  user = User.find_by(id: user_id)
  user ? { current_user: user } : false
}
```

Keep `allowed_origins` strict when authenticating with cookies: browsers send cookies with WebSocket upgrades from any site.

### Share executions with `broadcast: true`

By default graphql-ruby re-runs a subscription's query once per subscriber for every event, so each subscriber gets a result built with its own context. When subscribers of a topic can share one result, pass `broadcast: true` to `use GraphQL::Transport::Subscriptions` and mark the subscription field and every field its queries select as `broadcastable: true` (or set `default_broadcastable: true`). Subscribers whose queries are identical then share one execution per event. See [graphql-ruby's broadcast guide](https://graphql-ruby.org/subscriptions/broadcast.html).

### Brokers

| Broker | Use | Delivery |
|---|---|---|
| `GraphQL::Transport::Broker::Memory` (default) | One process (`falcon --count 1`), development, tests | In process |
| `GraphQL::Transport::Broker::Redis.new(url:, **redis_client_options)` | Several processes or hosts | At most once |

Each process keeps its own connections' subscriptions in memory and subscribes to one Redis channel per topic (`graphql-transport:event:<topic>`). `trigger` publishes the serialized object once; every process re-runs the queries of its own subscribers. ActiveRecord objects travel as GlobalIDs, so each process reloads the record.

Delivery is at most once. Events published while a process's Redis subscriber connection is down are lost; the broker reconnects with backoff (1 to 30 seconds) and subscribes to its channels again. If a client must not miss updates, have it re-query the current state when it reconnects.

### Instrumentation

When ActiveSupport::Notifications is loaded, these events are published:

| Event | Payload |
|---|---|
| `connect.graphql_transport` | `accepted` |
| `operation.graphql_transport` | `operation_name`, `operation_type` |
| `deliver.graphql_transport` | `topic`, `count` (subscribers delivered to) |
| `disconnect.graphql_transport` | `code` (the close code the server sent, `nil` when the client closed), `duration` |
| `broker.graphql_transport` | `event: :reconnect` |

Queries and variables are never logged.

## Supported versions

| Dependency | Versions |
|---|---|
| Ruby | 3.3, 3.4, 4.0 |
| graphql | >= 2.5, < 3 (tested with 2.6.16, with and without `GraphQL::Execution::Next`) |
| falcon | 0.5x (tested with 0.57.0) |
| async / async-websocket | 2.x / >= 0.30 |
| redis-client | 0.2x and later, for the Redis broker |
| graphql-ws client | 6.x (conformance-tested with 6.5.0) |

With `GraphQL::Execution::Next`, fields that return Hashes need `hash_key:`, and fields backed by instance methods need one of Next's resolver options (`resolve_static:`, `resolve_each:`, `resolve_batch:` or `resolve_legacy_instance_method:`).

## Limitations of 0.1

- Falcon is required. Puma is not supported.
- GraphQL over Server-Sent Events is not implemented yet.
- Delivery across processes is at most once (see Brokers).
- `max_message_bytes` is checked after a message has been received in full, so it does not bound the memory used while a very large message arrives.
- Server shutdown does not send 1001 (Going Away) yet.
- `@defer` and `@stream` are not supported.

## Development

```sh
bin/setup
bundle exec rake               # specs (need Redis on localhost:6379, or REDIS_URL) and RuboCop
(cd test/conformance && npm ci)
bundle exec rake conformance   # graphql-ws 6.5.0 client against Falcon, plus a 2-process Redis test
```

`compose.yml` starts Redis and PostgreSQL if they are not installed locally.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).

# graphql-transport

Serve a [graphql-ruby](https://graphql-ruby.org) schema over the [graphql-transport-ws](https://github.com/enisdenjo/graphql-ws/blob/master/PROTOCOL.md) protocol, so the official `graphql-ws` client and Apollo Client's `GraphQLWsLink` can run queries, mutations and subscriptions against it. The server is pure Ruby on [async-websocket](https://github.com/socketry/async-websocket). It runs in [Falcon](https://github.com/socketry/falcon) and in [Puma](https://puma.io). It also serves [GraphQL over HTTP](https://graphql.github.io/graphql-over-http/draft/), and [GraphQL over Server-Sent Events](https://github.com/enisdenjo/graphql-sse/blob/master/PROTOCOL.md) to the `graphql-sse` client. Subscriptions use graphql-ruby's own API (`GraphQL::Schema::Subscription`, `trigger`, `broadcast: true`), and events reach every server process through a broker (in-memory, Redis or PostgreSQL).

## Installation

```ruby
# Gemfile
gem "graphql-transport"
gem "falcon"       # or "puma"
gem "redis-client" # only for GraphQL::Transport::Broker::Redis
gem "pg"           # only for GraphQL::Transport::Broker::PostgreSQL
```

## Usage

Define a subscription the graphql-ruby way, install the subscriptions plugin in the schema, and build the Rack endpoint:

```ruby
class Types::PostUpdated < GraphQL::Schema::Subscription
  argument :id, ID
  field :post, Types::PostType, hash_key: :post # Execution::Next does not find :post in the Hash without hash_key

  def update(id:) = { post: object } # object is what trigger was given
end

class Types::SubscriptionType < GraphQL::Schema::Object
  field :post_updated, subscription: Types::PostUpdated
end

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
    token = payload&.dig("token")
    user = token && User.find_by_api_token(token) # without the check, nil finds a user that has no token
    user ? { current_user: user } : false # false closes the connection with 4403
  },
)
```

Mount it with `map("/graphql/ws") { run GRAPHQL_WS }` in `config.ru` and run the app with Falcon or Puma, or see [Running in Rails](#running-in-rails). Trigger events the graphql-ruby way, from any process that loads the schema, including background jobs without WebSocket connections:

```ruby
AppSchema.subscriptions.trigger(:post_updated, { id: post.id }, post)
```

This reaches the clients that subscribed with that `id`, for example with `subscription { postUpdated(id: "1") { post { title } } }`. Without the `update` method, graphql-ruby would look for `post` on the object itself. To decide who may subscribe, define [`authorized?`](https://graphql-ruby.org/subscriptions/subscription_classes.html) in the class.

On the client, use `graphql-ws` (`createClient({ url: "wss://app.example.com/graphql/ws" })`) or Apollo's `GraphQLWsLink`. The legacy `subscriptions-transport-ws` protocol (subprotocol `graphql-ws`) is not supported.

### Options

| Option | Default | Meaning |
|---|---|---|
| `schema:` | required | The GraphQL schema |
| `allowed_origins:` | required | Array of allowed `Origin` values, such as `https://app.example.com` without a trailing slash, or `:any`. A mismatching upgrade request gets HTTP 403 and the text "This Origin is not in allowed_origins". Add `http://localhost:3000` or the like for development. Requests without `Origin` (non-browser clients) are accepted |
| `on_connect:` | `->(_payload, _request) { {} }` | Called with the `connection_init` payload and the upgrade request (`Rack::Request`). Return a Hash to use as the base context of every operation on the connection, or `false`/`nil` to close with 4403 |
| `on_disconnect:` | `nil` | Called once with the Hash that `on_connect` returned, when the connection has ended; see [Knowing who is connected](#knowing-who-is-connected) |
| `connection_key:` | `nil` | Called with the Hash that `on_connect` returned. The key it returns lets you [close the connection](#closing-the-connections-of-a-user) |
| `connection_init_timeout:` | `3` | Seconds to wait for `connection_init` before closing with 4408 |
| `keepalive:` | `25` | Seconds between server `ping` messages after `connection_ack`; `0` disables |
| `pong_timeout:` | `10` | Seconds to wait for `pong` after a server `ping` before closing with 4408; `0` disables |
| `max_operations_per_connection:` | `100` | A `subscribe` beyond this gets an `error` message |
| `max_message_bytes:` | `65536` | A larger message closes the connection with 4400, without being read into memory |
| `max_outbox:` | `1000` | Outgoing messages that may wait for a client that reads slowly; more closes with 1013, which `graphql-ws` retries |
| `allowed_operations:` | `%i[query mutation subscription]` | Other operation types get an `error` message |
| `revalidate_every:` | `nil` | Seconds between calls of `on_revalidate` on an open connection; `nil` disables |
| `on_revalidate:` | `nil` | Called with the context `on_connect` returned. Return `false`/`nil` to close with 4403, for example when the user's access was revoked. Required with `revalidate_every:` |

Operation context gets `transport: { session:, operation_id: }` merged into the `on_connect` Hash. Limit query cost in the schema; see [Limits for the schema](#limits-for-the-schema).

A client that takes no data for `keepalive` + `pong_timeout` seconds is closed with 4408. When the server stops, connections close with 1001, and clients connect again (see [Clients that reconnect](#clients-that-reconnect)). Falcon kills its workers 1 second after asking them to stop; raise that with `falcon serve --graceful-stop` if you hold many connections per process. WebSocket compression (permessage-deflate) is not negotiated, because it keeps about 150 KB of state per connection.

### Running in Rails

Build the endpoints in `config/routes.rb`, without a constant. An initializer cannot refer to the schema, and Rails loads the routes again when it reloads the code:

```ruby
Rails.application.routes.draw do
  on_connect = lambda do |payload, request| # payload is nil for SSE and HTTP
    token = payload&.dig("token") || request.get_header("HTTP_AUTHORIZATION")&.delete_prefix("Bearer ")
    user = token && User.find_by_api_token(token)
    user ? { current_user: user } : false
  end
  options = { schema: AppSchema, allowed_origins: ["https://app.example.com"], on_connect: on_connect }
  mount GraphQL::Transport::WebSocket::App.new(**options), at: "/graphql/ws"
  mount GraphQL::Transport::SSE::App.new(**options), at: "/graphql/stream"
  mount GraphQL::Transport::HTTP::App.new(**options), at: "/graphql/http"
end
```

- Puma needs no other setting; see [Falcon or Puma](#falcon-or-puma). For Falcon, start the app in development with `bin/rails server -u falcon`, because Rails prefers Puma if both are in the Gemfile. `falcon serve` on macOS crashes at the first PostgreSQL connection, with or without this gem; set `PGGSSENCMODE=disable` there.
- The app needs `config.active_support.isolation_level = :fiber`. All connections of a process share one thread, and with `:thread` one client would run with the `CurrentAttributes` and the database connection of another. Falcon sets this itself unless your Gemfile has `require: false` for it. An app without it gets an error at the first request.
- Use `GraphQL::Dataloader::AsyncDataloader` if the schema uses a dataloader, with graphql 2.6.5 or later. In older versions an operation stops forever when a source waits for the database. `GraphQL::Dataloader` resolves fields in blocking fibers, so while one waits for the database or an HTTP response, no other client of the process is served.
- Operations, updates and the callbacks run in the application's executor. Database connections that they lease go back to the pool when they end, and not when the client disconnects. Fields that a dataloader resolves run in fibers of their own, so call `with_connection` there instead of `lease_connection`.

### Falcon or Puma

In Puma, a connection takes one of the server's threads only until it is open. Then a thread of this gem, one per process, takes over its socket. It serves all WebSockets and SSE responses of the process and runs their operations and updates, as Falcon's only thread does. `RAILS_MAX_THREADS` therefore does not limit how many clients can connect, and requests to the rest of the app keep Puma's threads. With 1,000 open WebSockets in a Puma of 3 threads, events arrived as fast as in Falcon, and other requests got their answers in less than a millisecond in our measurement.

- Puma has to be 6.1 or later, and cannot use its own TLS (`ssl://`) for these connections. Let a proxy in front of it take the TLS connections, as is usual.
- An operation that computes for long holds up all connections of its process, in Falcon as in Puma. In Puma it also competes with the other requests for Ruby's lock. Add workers (`WEB_CONCURRENCY`), or run the endpoints in processes of their own.
- When Puma stops, clients get 1001 as in Falcon. The process waits up to 5 seconds for their answers. A hot restart (`SIGUSR2`) of a Puma without workers cuts the connections without it, and clients connect again.

### The viewer in resolvers

Take the viewer from `context[:current_user]`, and not from `Current.user`. The callbacks, each operation and each update start with empty `CurrentAttributes`, and with `isolation_level = :fiber` the fibers in which graphql-ruby's dataloader resolves fields do not inherit them either. If your resolvers or models already use `Current.user`, set it for each operation and hand it on to these fibers:

```ruby
class AppDataloader < GraphQL::Dataloader::AsyncDataloader
  def get_fiber_variables = super.merge(current_user: Current.user)

  def set_fiber_variables(variables)
    Current.user = variables[:current_user]
    super(variables.except(:current_user))
  end
end

module CurrentUserTrace
  def execute_multiplex(multiplex:)
    Current.set(user: multiplex.queries.first.context[:current_user]) { super }
  end
end

class AppSchema < GraphQL::Schema
  use AppDataloader # in place of AsyncDataloader
  trace_with CurrentUserTrace
end
```

`on_connect` runs once, but a connection can stay open for days, and its operations and updates keep getting the same user object. Reload it from time to time if your `authorized?` methods depend on its columns:

```ruby
revalidate_every: 60,
on_revalidate: ->(context) { context[:current_user].reload.active? },
```

A user that was deleted makes `reload` raise, which closes the connection too.

### Shards

`connected_to(shard: ...)` in a middleware, such as Rails' shard selector, does not cover the operations of a WebSocket, nor any update, and an event's record is read from the default shard. A subscriber would get the record that has the same id there, without an error. If your app switches shards:

1. Return the shard from `on_connect`, and switch to it for each operation and update. The dataloader has to hand it on to its fibers as well:

   ```ruby
   module ShardTrace
     def execute_multiplex(multiplex:)
       ApplicationRecord.connected_to(shard: multiplex.queries.first.context[:shard]) { super }
     end
   end

   class AppDataloader < GraphQL::Dataloader::AsyncDataloader
     def get_fiber_variables
       super.merge(connection: { role: ApplicationRecord.current_role, shard: ApplicationRecord.current_shard })
     end

     def set_fiber_variables(variables)
       ApplicationRecord.connecting_to(**variables[:connection]) # until this fiber ends
       super(variables.except(:connection))
     end
   end
   ```

2. Trigger with the record's id in place of the record, and give the shard as the scope, so that the event reaches only the subscribers of that shard:

   ```ruby
   class Types::PostUpdated < GraphQL::Schema::Subscription
     subscription_scope :shard # from the context
     argument :id, ID
     field :post, Types::PostType, hash_key: :post

     def update(id:) = { post: Post.find(object) }
   end

   AppSchema.subscriptions.trigger(:post_updated, { id: post.id }, post.id, scope: ApplicationRecord.current_shard)
   ```

### Authenticating with a Rails session cookie

```ruby
on_connect: ->(_payload, request) {
  user_id = ActionDispatch::Request.new(request.env).cookie_jar.encrypted[:user_id]
  user = User.find_by(id: user_id)
  user ? { current_user: user } : false
}
```

Keep `allowed_origins` strict when authenticating with cookies: browsers send cookies with WebSocket upgrades from any site.

### GraphQL over Server-Sent Events

For clients that cannot use WebSockets, mount this endpoint next to the other one. Both share the schema's subscriptions and broker:

```ruby
GRAPHQL_SSE = GraphQL::Transport::SSE::App.new(
  schema: AppSchema,
  allowed_origins: ["https://app.example.com"],
  on_connect: ->(_payload, request) { # _payload is always nil
    token = request.get_header("HTTP_AUTHORIZATION")&.delete_prefix("Bearer ")
    user = token && User.find_by_api_token(token)
    user ? { current_user: user } : false # false answers 403
  },
)
```

It implements the "distinct connections mode" of the [graphql-sse protocol](https://github.com/enisdenjo/graphql-sse/blob/master/PROTOCOL.md): each operation is one request, and its response streams `next` events and then `complete`. This is the default mode of the `graphql-sse` client. urql needs no other package: a client with this endpoint as its `url` and `fetchSubscriptions: true` runs queries, mutations and subscriptions on it. Browsers allow only 6 connections per host over HTTP/1.1, so serve it over HTTP/2.

If you cannot, pass `single_connection: true` to also serve clients created with `singleConnection: true`. All operations of such a client share one stream. The stream lives in one server process, and every request of the client has to reach that process, so run Falcon with `--count 1`, and with several hosts route each client to the same one. `on_connect` runs for the reservation of the stream and for each operation.

Apollo Client needs no other package either. The endpoint also speaks the [multipart subscription protocol](https://www.apollographql.com/docs/graphos/routing/operations/subscriptions/multipart-protocol), with which `HttpLink` sends subscriptions:

```js
new HttpLink({
  uri: ({ operationType }) => (operationType === "subscription" ? "/graphql/stream" : "/graphql"),
})
```

The options below apply to it as well. Apollo Client does not connect again by itself, so add its `RetryLink`.

Requests are a `POST` with a JSON body, or a `GET` with `query`, `operationName` and `variables` parameters, which cannot run a mutation. Both need `Accept: text/event-stream`, or that of the multipart subscription protocol. The endpoint checks `Origin` but does not send CORS headers; add them with a middleware such as rack-cors for pages of other origins.

The options `schema:`, `allowed_origins:`, `on_connect:`, `on_disconnect:`, `connection_key:` and `allowed_operations:` work as above, and these differ:

| Option | Default | Meaning |
|---|---|---|
| `keepalive:` | `25` | Seconds without an event after which a comment is sent; `0` disables. Over HTTP/1.1 a client that went away is noticed only when something is sent, so its subscription may stay for up to about two of these intervals |
| `max_message_bytes:` | `65536` | A larger request body gets HTTP 413 |
| `max_outbox:` | `1000` | Events that may wait for a client that reads slowly; more aborts the response, which `graphql-sse` retries |
| `revalidate_every:`, `on_revalidate:` | `nil` | As above, but a client whose access was revoked sees an aborted response. If it connects again, `on_connect` decides |
| `single_connection:` | `false` | Whether to serve the "single connection mode" too |
| `max_operations_per_connection:` | `100` | An operation beyond this on one shared stream gets HTTP 429 |

### GraphQL over HTTP

For queries and mutations without a WebSocket, mount this endpoint:

```ruby
GRAPHQL_HTTP = GraphQL::Transport::HTTP::App.new(
  schema: AppSchema,
  allowed_origins: ["https://app.example.com"],
  on_connect: ->(_payload, request) { # the same lambda as for SSE works
    token = request.get_header("HTTP_AUTHORIZATION")&.delete_prefix("Bearer ")
    user = token && User.find_by_api_token(token)
    user ? { current_user: user } : false # false answers 403
  },
)
```

It passes every audit of the [graphql-http](https://github.com/graphql/graphql-http) package. A `POST` takes a JSON body. A `GET` takes `query`, `operationName` and `variables` parameters, and a mutation in a `GET` gets 405. A client whose `Accept` names `application/graphql-response+json` gets status 400 when the operation did not run, for example because of a validation error; any other client gets `application/json` and status 200.

The options are `schema:`, `allowed_origins:`, `on_connect:`, `max_message_bytes:` (a larger body gets 413), `max_upload_bytes:` and `max_batch_size:` (see below) and `allowed_operations:` (default `%i[query mutation]`; it cannot include `:subscription`). As with SSE, the endpoint does not send CORS headers. This endpoint alone does not need Falcon.

#### Batches

Set `max_batch_size:` to accept an array of up to that many operations in one request, as Apollo Client's `BatchHttpLink` sends them. The response is the array of their responses, in the same order and with status 200. It is `nil` by default, which refuses arrays with 400.

The operations run together with graphql-ruby's `multiplex`: they share a dataloader, so a record that several of them select is loaded once, and the schema's `max_complexity` limits their sum. If the sum is higher, every operation fails, and if a resolver raises an error that the schema does not rescue, so does the request. `on_connect` runs once, and each operation gets a copy of its Hash. If you limit how often a client may call something, such as a login, count operations and not requests.

#### File uploads

Set `max_upload_bytes:`, the largest request with files, to accept the [GraphQL multipart request specification](https://github.com/jaydenseric/graphql-multipart-request-spec). It is `nil` by default, which refuses such requests with 415. Give the arguments the type `GraphQL::Transport::HTTP::UploadType`, a scalar named `Upload`:

```ruby
field :add_avatar, UserType, null: false do
  argument :image, GraphQL::Transport::HTTP::UploadType
end

def add_avatar(image:) # has io, filename and content_type, which the client chose
  current_user.avatar.attach(image.to_h) # Active Storage
  current_user
end
```

The file is deleted when the operation ends, so copy it if a job reads it later. `on_connect` runs before the files are read. `max_message_bytes` limits the request without its files. With `max_batch_size:`, a batch can have files too.

Browsers let any site send a form to yours without a CORS request, so a request with files needs a header that a form cannot have: `GraphQL-Require-Preflight` or Apollo's `Apollo-Require-Preflight`, with any value.

### Persisted documents

The three endpoints can run operations that the client names instead of sending. Pass `persisted_documents:` a Hash of documents by id, or a lambda that takes the id and returns the document or `nil`:

```ruby
GRAPHQL_HTTP = GraphQL::Transport::HTTP::App.new(
  schema: AppSchema,
  allowed_origins: ["https://app.example.com"],
  persisted_documents: JSON.parse(File.read("config/persisted.json")), # { "<SHA-256>" => "query ..." }
  persisted_documents_only: Rails.env.production?,
)
```

The id is `documentId`, as in the GraphQL over HTTP draft, or `extensions.persistedQuery.sha256Hash`, as Apollo's clients send it. The prefix `sha256:` is removed before the lookup. A client that sends no `query` with an unknown id gets the error `PersistedQueryNotFound`. With `graphql-ws`, whose client insists on a `query`, send `{ query: "", documentId }`. Apollo Client's `PersistedQueryLink` works with the HTTP endpoint as it is. The file that Apollo's `generate-persisted-query-manifest` writes holds a list, so make a Hash of it:

```ruby
manifest = JSON.parse(File.read("persisted-query-manifest.json"))
persisted_documents: manifest["operations"].to_h { |operation| operation.values_at("id", "body") },
```

By default the endpoints do not keep the documents that clients send, so `PersistedQueryLink` sends every request twice whose document is not in `persisted_documents:`. For automatic persisted queries, where the first client that sends a document makes it known, pass `register_document:` too:

```ruby
persisted_documents: ->(id) { Rails.cache.read("graphql/#{id}") },
register_document: ->(id, document) { Rails.cache.write("graphql/#{id}", document, expires_in: 1.week) },
```

It is called with a document that comes with its SHA-256, and not if the two do not match. Clients choose what goes in, so use a cache with a size limit that all server processes share. It cannot be combined with the next two options, which rely on documents of your own.

With `persisted_documents_only: true` nothing else runs, so nobody can send a query that your own clients do not use. That includes introspection: write the schema to a file with `AppSchema.to_definition` for tools that need it. A client that sends a whole document may continue to do so if the SHA-256 of its text is a known id. [graphql_rbs](https://github.com/ydah/graphql_rbs) writes such a file with `persisted_documents` in its config.

`validate_persisted_once: true` validates each of these documents at its first use in a process, and not again. In our measurement a query of 2 KB then took 0.8 ms of CPU time instead of 1.9, and one of 100 bytes 0.21 ms instead of 0.27, both with fields that load nothing. Variables, `max_depth` and `max_complexity` are still checked each time. That first validation has an empty context, so a document with a field that `visible?` hides from it is validated each time as before. Do not use the option if `visible?` hides from some clients what it shows with an empty context: a query for such a field would raise an error, and a hidden argument would be ignored.

### Limits for the schema

The options above limit how much a client sends and how many operations it runs. What one operation may cost is for the schema to limit, and graphql-ruby has no limits by default. Set these if anyone but your own code can send queries:

```ruby
class AppSchema < GraphQL::Schema
  max_depth 15
  max_complexity 300
  validate_max_errors 20          # stop validating after this many errors
  max_query_string_tokens 5_000   # refuse longer documents before parsing them
end
```

The last two matter for queries that never run. A query of 64 KB that selects an unknown field over and over got a response of 6 MB, one error for each, which took 320 ms in which the process served nobody else. With these limits it took 3 ms. Choose numbers above those of your own largest query. With `persisted_documents_only: true`, clients cannot send such a query at all.

### Share executions with `broadcast: true`

By default graphql-ruby re-runs a subscription's query once per subscriber for every event, so each subscriber gets a result built with its own context. When subscribers of a topic can share one result, pass `broadcast: true` to `use GraphQL::Transport::Subscriptions` and mark the subscription field and every field its queries select as `broadcastable: true` (or set `default_broadcastable: true`). Subscribers whose queries are identical then share one execution per event. With 1,000 WebSocket subscribers and a query for three fields, delivering an event took about 20 µs of CPU time per subscriber in our measurement, instead of 320 to 360 µs. See [graphql-ruby's broadcast guide](https://graphql-ruby.org/subscriptions/broadcast.html).

> [!WARNING]
> All these subscribers get the result of one of them. With `default_broadcastable: true`, set `broadcastable: false` on every field that reads the context, and on every list whose type defines `scope_items` or `authorized?` by the viewer. graphql-ruby does not find them, and would send one viewer's rows to the others.

For subscriptions that need a result of their own per subscriber, `use GraphQL::Transport::Subscriptions, validate_update: false` skips the validation of a query that was already validated when the client subscribed. It took 17 to 22% of the CPU time of a delivery in our measurement. Do not use it if fields can become invisible to a client that has already subscribed, because updates then no longer check for that.

These results are built one after another, so the time that each waits for the database or another service adds up. `use GraphQL::Transport::Subscriptions, concurrency: 10` builds the results of ten subscribers at the same time. With 100 subscribers and 5 ms of waiting each, the last one got the event after about 0.15 seconds instead of 0.9. Events of a topic still arrive in order. Each result may take a database connection of its own, so choose a number below the size of the pool. It has no effect with `GraphQL::Dataloader`, whose fibers block; use `GraphQL::Dataloader::AsyncDataloader`.

Each result also loads its records again. `use GraphQL::Transport::Subscriptions, shared_dataloader: true` keeps one dataloader for all subscribers of an event, so a record that every subscriber selects is loaded once per event instead of once per subscriber. With 100 subscribers and one load of 2 ms each, an event took 16 ms instead of 280. The schema needs `use GraphQL::Dataloader` or `use GraphQL::Dataloader::AsyncDataloader`; with `concurrency: 10`, up to ten dataloaders load the record. Turn it on only if every `GraphQL::Dataloader::Source` whose result depends on the viewer takes the viewer as an argument, as in `dataloader.with(LikedByViewer, context[:current_user])`. A source that finds the viewer elsewhere, such as in `Current.user`, would give one subscriber the data of another.

The fields of [graphql-nested_connections](https://github.com/ydah/graphql-nested_connections) are such sources, also with a `filter:` that depends on the viewer: it loads together only for the subscribers who see the same rows. An event for 100 subscribers who select a post's latest comment, its first three comments and their `totalCount` took 5 queries instead of 302.

### Brokers

| Broker | Use | Delivery |
|---|---|---|
| `GraphQL::Transport::Broker::Memory` (default) | One process (`falcon serve --count 1`, Puma without workers), development, tests | In process |
| `GraphQL::Transport::Broker::Redis.new(url:, **redis_client_options)` | Several processes or hosts | At most once |
| `GraphQL::Transport::Broker::PostgreSQL.new(url:, **pg_connect_options)` | Several processes or hosts, without Redis | At most once |

Each process keeps its own connections' subscriptions in memory and subscribes to one broker channel per topic (`graphql-transport:event:<schema>:<topic>`), so schemas can share a broker. `Memory` reaches only the clients of the process that calls `trigger`. A background job, a console and `bin/rails runner` are processes of their own, and `falcon serve` starts one for every CPU unless you pass `--count 1`. In a Puma with several workers (`WEB_CONCURRENCY`), a request for a WebSocket or SSE raises an error when the broker is `Memory`. `falcon serve` cannot tell its processes how many there are, so there the gem only logs a warning, unless you pass a `broker:`. `trigger` publishes the serialized object once; every process re-runs the queries of its own subscribers. ActiveRecord objects travel as GlobalIDs, so each process reloads the record, from the default shard (see [Shards](#shards)). A Rails app without Active Job has to `require "global_id/railtie"` in `config/application.rb` for that. Without Rails, add the `globalid` gem, set `GlobalID.app = "my-app"`, and `include GlobalID::Identification` in the models that you pass to `trigger`. `trigger` raises `GraphQL::Error` for an object that has neither a GlobalID nor a JSON form. When Rails reloads code in development, the schema starts over with no subscribers, so the server closes the open connections. `graphql-ws` and `graphql-sse` connect and subscribe again by themselves.

With Active Record 7.2 or later, a `trigger` inside a transaction sends its event after the commit, and not at all after a rollback. Before the commit, the subscribers would read the old record or none, since their queries run on other database connections. If the broker then cannot send the event, `trigger` can no longer raise the error, and the changes are saved. The error is logged and reported to `Rails.error`. Call `trigger` in the transaction itself, not in a job that the transaction enqueues. By default, Rails 8.1 may run that job before the commit, and the clients then get the old values without an error. If it has to be a job, set `self.enqueue_after_transaction_commit = true` in its class. To report progress from a long transaction, call `trigger` from another thread. With older versions, call it in an `after_commit` callback.

Delivery is at most once. Events published while a process's subscriber connection to Redis or PostgreSQL is down are lost; the broker reconnects with backoff (1 to 30 seconds) and subscribes to its channels again. The first clients of a process wait for this connection, for up to 2 seconds. It notices a connection that died without a sign, as when the server's host disappears, within 25 seconds. Outside a transaction, `trigger` raises the error of the client library (`RedisClient::Error` or `PG::Error`) when it cannot send the event, and does not send it again. If a client must not miss updates, have it re-query the current state when it reconnects, as [below](#clients-that-reconnect), and pass `reconnect_clients: true` to `use GraphQL::Transport::Subscriptions`. When the broker has connected again, that disconnects the clients of the process that have a subscription or a `connection_key`, since they may have missed an event or a `disconnect`: a WebSocket closes with 1012, and an SSE response is aborted. All of them then connect again within a short time, as after a deployment. Before `trigger` uses a connection that was idle for a second or more, it asks the server whether the connection still works.

The PostgreSQL broker uses `LISTEN` and `NOTIFY` on two connections of its own per process, not on those of your application. An event, which is the topic and the serialized object, can take at most 7,999 bytes; a larger one raises `GraphQL::Transport::Broker::PostgreSQL::PayloadTooLarge` in `trigger`. ActiveRecord objects are small, since they travel as GlobalIDs. All topics share the channel `graphql_transport`, so every process receives every event. `LISTEN` does not work through PgBouncer's transaction pooling; connect to PostgreSQL directly.

### Clients that reconnect

`graphql-ws` retries after a connection closes, but by default it gives up as soon as an attempt to connect fails, as it does while the server restarts. Its subscriptions then end with an error. It also does not notice a connection that died without a sign, as when a phone changes networks. These options cover both:

```js
let timeout;
const client = createClient({
  url: "wss://app.example.com/graphql/ws",
  shouldRetry: () => true, // also when the server cannot be reached
  retryAttempts: Infinity, // the default is 5
  retryWait: (retries) =>
    new Promise((resolve) => setTimeout(resolve, Math.min(2 ** retries, 30) * 1000 + Math.random() * 3000)),
  keepAlive: 10_000, // send a ping after this long, and drop the connection if no pong comes
  on: {
    ping: (received) => {
      if (!received) timeout = setTimeout(() => client.terminate(), 5_000);
    },
    pong: (received) => {
      if (received) clearTimeout(timeout);
    },
    connected: (_socket, _payload, wasRetry) => {
      if (wasRetry) refetch(); // query what may have changed in the meantime
    },
  },
});
```

`refetch` is yours to write. The client subscribes again by itself, and still stops at the close codes that it treats as fatal, such as 4401 and 4500. `graphql-sse` retries when the server cannot be reached without any option, 5 times unless you set `retryAttempts:`. It has no check for a connection that died without a sign.

### Knowing who is connected

`on_disconnect:` is the counterpart of `on_connect:`, for example to show who is online:

```ruby
on_connect: ->(payload, _request) {
  token = payload&.dig("token") or next false
  user = User.find_by_api_token(token) or next false
  user.connections.create!.then { |connection| { current_user: user, connection: connection } }
},
on_disconnect: ->(context) { context[:connection].destroy! },
```

It gets the same Hash, once for each WebSocket or SSE response that `on_connect` accepted, whether the client closed it, lost it, or the server did. A client that vanished without a sign counts as connected until the server notices, over a WebSocket after up to `keepalive` + `pong_timeout` seconds. An error that it raises is logged. A process that is killed calls nothing, and Falcon kills its workers 1 second after asking them to stop, so also remove entries that are older than your clients stay connected.

Over SSE, every operation is a connection, and with `single_connection: true` `on_connect` also runs for each operation while `on_disconnect` runs once for the stream, with the Hash of its reservation. `GraphQL::Transport::HTTP::App` does not have the option.

### Closing the connections of a user

A connection stays open when its user logs out or loses access. Give the connections a key, and close them by it from anywhere: a controller, a job, a resolver or another process.

```ruby
connection_key: ->(context) { context[:current_user].id }, # an option of the WebSocket and the SSE endpoint
```

```ruby
user.update!(suspended: true)
AppSchema.subscriptions.disconnect(user.id)
```

A WebSocket closes with 4403 and an SSE response is aborted, as with `on_revalidate`. Clients such as `graphql-ws` connect again then, so `on_connect` has to refuse the user. In a transaction, the call takes effect after the commit, when `on_connect` sees the change.

The key is compared as text, so give an id and not the user itself, and a connection whose key is `nil` has none. The call closes the connections of `AppSchema`; another schema has a `disconnect` of its own. It goes through the broker of the schema, so with several processes it needs Redis or PostgreSQL. Like an event, it is lost for a process whose connection to the broker is down at that moment, unless the schema has [`reconnect_clients: true`](#brokers), and it misses a client whose `on_connect` is still running. Where that matters, set `revalidate_every:` too; it can then be long.

With `single_connection: true`, a stream has the keys of its reservation and of every operation it ran, and each of them closes it.

### Instrumentation

When ActiveSupport::Notifications is loaded, these events are published:

| Event | Payload |
|---|---|
| `connect.graphql_transport` | `transport` (`:websocket` or `:sse`), `accepted` |
| `operation.graphql_transport` | `operation_name`, `operation_type`, `errors` (how many the response has; one that has only errors, such as a query that is not valid, counts too). An operation that raised has the `exception` of ActiveSupport instead, and no name unless the request gave one |
| `batch.graphql_transport` | `operations`, an array of `{ operation_name:, operation_type:, errors: }`, in place of an `operation` event for each. Those that were refused before they ran are not in it |
| `deliver.graphql_transport` | `topic`, `count` (subscribers delivered to), `failed` (subscribers without a result because an error was raised) |
| `disconnect.graphql_transport` | `transport`, `duration`, and for a WebSocket `code` (the close code the server sent, `nil` when the client closed), for SSE `reason` (why the server cut the response off, such as `the client reads too slowly`, otherwise `nil`) |
| `broker.graphql_transport` | `event: :disconnect` and `error` when the process can no longer receive events from Redis or PostgreSQL, then once `event: :reconnect` and `duration`, the seconds in between. Events published in that time are lost. A connection that died without a sign is noticed up to 25 seconds later |

With SSE, every operation is a connection. In the single connection mode a connection is a reserved stream. A refused SSE request publishes no `disconnect`. Queries and variables are never logged.

In a Rails app, `Rails.error` hears of every error that an operation, an update or a callback raises, and so do the error trackers that subscribe to it.

`GraphQL::Transport.stats` returns what the current process is serving, for a metrics endpoint for example. Each process has its own numbers.

```ruby
GraphQL::Transport.stats
# => { connections: 120, operations: 240, topics: 35, max_outbox_size: 2 }
```

`connections` counts WebSockets and SSE responses, `topics` counts the topics with at least one subscriber, and `max_outbox_size` is the number of messages waiting on the connection where most are waiting. Compare it with `max_outbox:`.

To plan memory: with 5,000 idle subscriptions, each on a connection of its own, a process grew by 212 KB per WebSocket and 94 KB per SSE response on Ruby 4.1, and by 224 KB and 105 KB on Ruby 4.0 (on macOS). It does not shrink when they close, but the next connections reuse the memory.

### Testing subscriptions

`GraphQL::Transport::Testing.subscribe` runs a subscription without a server, and collects what the client would receive while its block runs:

```ruby
require "graphql/transport/testing"

query = "subscription($id: ID!) { postUpdated(id: $id) { post { title } } }"
GraphQL::Transport::Testing.subscribe(AppSchema, query, variables: { id: post.id }, context: { current_user: user }) do |client|
  AppSchema.subscriptions.trigger(:post_updated, { id: post.id }, post)
  expect(client.results.last).to eq("data" => { "postUpdated" => { "post" => { "title" => "Hello" } } })
end
```

`context:` is what `on_connect` would return. `results` starts with the answer to the subscription itself if its `subscribe` method returns one, or with the errors that kept it from starting. `completed?` tells whether the server ended the subscription. Nest the calls to test several clients. An error raised while an update is built is logged, as on a server, and adds no result.

The schema needs the in-memory broker in the test environment, for example with `broker: Rails.env.test? ? GraphQL::Transport::Broker::Memory.new : GraphQL::Transport::Broker::Redis.new(url: ENV.fetch("REDIS_URL"))`. The SSE endpoint raises an error in a Rails integration test, because it needs Falcon. Queries and mutations over `GraphQL::Transport::HTTP::App` work there.

### Type checking

The gem ships RBS signatures of its public API. In a Steepfile, `library "graphql-transport"` loads them. Classes of graphql-ruby are untyped in them.

## Supported versions

| Dependency | Versions |
|---|---|
| Ruby | 3.3, 3.4, 4.0, 4.1 |
| graphql | >= 2.5, < 3 (tested with 2.5.0 and the latest 2.6, with and without `GraphQL::Execution::Next`) |
| falcon | 0.5x (tested with 0.58.0) |
| puma | >= 6.1 (tested with 6.1.0, 6.6.1, 7.2.0 and 8.2.1) |
| async / async-websocket | 2.x / >= 0.30 |
| redis-client | 0.2x and later, for the Redis broker |
| pg | 1.x (tested with 1.7.1), for the PostgreSQL broker |
| graphql-ws client | 6.x (conformance-tested with 6.5.0) |
| graphql-sse client | 2.x (conformance-tested with 2.6.4) |
| Apollo Client | 4.x, for `HttpLink` (conformance-tested with 4.3.12) |
| urql | 6.x of `@urql/core`, for `fetchSubscriptions` (conformance-tested with 6.0.4) |
| graphql-http audits | 1.23.3 |

With `GraphQL::Execution::Next`, fields that return Hashes need `hash_key:`, and fields backed by instance methods need one of Next's resolver options (`resolve_static:`, `resolve_each:`, `resolve_batch:` or `resolve_legacy_instance_method:`).

## Limitations

- WebSockets and SSE need Falcon or Puma. With another server, such as WEBrick, their requests raise an error.
- The single connection mode of GraphQL over Server-Sent Events needs every request of a client to reach the same process.
- Delivery across processes is at most once (see Brokers).
- `@defer` and `@stream` are not supported.

## Development

```sh
bin/setup
bundle exec rake               # specs and RuboCop
(cd test/conformance && npm ci)
bundle exec rake random        # clients that act in random orders; SEEDS=1..100 chooses them
bundle exec rake conformance   # the graphql-ws, graphql-sse, Apollo and urql clients against Falcon and Puma, also with 2 processes

# Changes the code of a Rails application that has open subscriptions; RAILS=main takes the development version of Rails,
# and SERVER=puma runs it in Puma
export BUNDLE_GEMFILE=gemfiles/rails.gemfile
bundle install && bundle exec ruby -W0 test/rails/run.rb
```

The specs and the conformance tests need Redis on localhost:6379 (or `REDIS_URL`) and a local PostgreSQL database `graphql_transport_test` (or `POSTGRES_URL`). `compose.yml` starts Redis and PostgreSQL if they are not installed locally; its PostgreSQL needs `POSTGRES_URL=postgresql://postgres:postgres@localhost:5432/graphql_transport_test`.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).

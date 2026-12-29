## [Unreleased]

### Added

- WebSockets and SSE work in Puma 6.1 and later. All connections of a process share one thread of this gem, so they do not take Puma's own
- `broker.graphql_transport` tells when a process loses its connection to Redis or PostgreSQL, with the `error`, and for how long it received no events, with the `duration` of `event: :reconnect`
- `GraphQL::Transport::SSE::App`, GraphQL over Server-Sent Events in the distinct connections mode of the graphql-sse protocol, and with `single_connection: true` in its single connection mode
- `GraphQL::Transport::SSE::App` also speaks the multipart subscription protocol, so that `HttpLink` of Apollo Client runs subscriptions without another package
- `GraphQL::Transport::HTTP::App`, GraphQL over HTTP for queries and mutations, and with `max_upload_bytes:` for file uploads
- `max_batch_size:` of `GraphQL::Transport::HTTP::App` accepts several operations in one request, as Apollo Client's `BatchHttpLink` sends them
- A batch can have files, in the form of the GraphQL multipart request specification
- `GraphQL::Transport::Broker::PostgreSQL`, a broker on `LISTEN` and `NOTIFY`
- `persisted_documents:` runs operations that a client names by an id or SHA-256, and `persisted_documents_only: true` refuses all others
- `register_document:` keeps the documents that clients send with their SHA-256, for Apollo's automatic persisted queries
- `validate_persisted_once: true` validates a persisted document once per process instead of at every request. A query of 2 KB takes less than half the CPU time
- `revalidate_every:` and `on_revalidate:`, which close a connection or an SSE response whose access was revoked
- `on_disconnect:` is called with what `on_connect` returned when a WebSocket or SSE connection has ended, for example to show who is online
- `connection_key:` and `AppSchema.subscriptions.disconnect(key)` close the connections of a user in every process at once, for example when the user is suspended
- `use GraphQL::Transport::Subscriptions, reconnect_clients: true` disconnects the clients that may have missed an event while the broker had no connection, so that they connect again and load the current state
- Connections close with 1001 when the server stops
- Operations, updates, `on_connect` and `on_revalidate` run in the executor of a Rails application. An `on_connect` that leased a database connection kept it until the client disconnected, and over SSE an operation did too
- The SSE endpoint publishes `connect` and `disconnect` events, and both events have the `transport`. `disconnect` has the `reason` when the server cut the response off
- When Rails reloads code in development, open connections close so that clients subscribe again to the new schema. They stayed open and received no more events
- `use GraphQL::Transport::Subscriptions, concurrency: 10` builds the results of several subscribers of an event at the same time
- `use GraphQL::Transport::Subscriptions, shared_dataloader: true` loads a record once for all subscribers of an event, instead of once for each
- `GraphQL::Transport::Testing.subscribe`, in `graphql/transport/testing`, tests a subscription without a server. It says so when the schema lacks the plugin or the in-memory broker
- The `operation` and `batch` events have the number of `errors`
- RBS signatures of the public API, with which Steep finds a misspelled option or a wrong value
- `GraphQL::Transport.stats` returns the number of connections, operations and topics, and the longest outbox

### Changed

- `persisted_documents:` refuses a Hash whose values are not texts, such as the manifest that Apollo's `generate-persisted-query-manifest` writes. No operation was found then. The README shows how to convert it
- WebSockets and SSE raise an error in a Puma with several workers when the schema has only the in-memory broker, and `falcon serve` logs a warning when the schema names no broker. Clients missed the events of the other processes without a sign
- Mistakes in the configuration raise an `ArgumentError` when the application boots: an `on_connect:` or `on_revalidate:` that takes another number of arguments, `persisted_documents:` in a form in which no id is found, and a wrong or misspelled option of `use GraphQL::Transport::Subscriptions`. Clients got a 4500, or `PersistedQueryNotFound`, and a misspelled option had no effect
- An event that the broker cannot send after the commit of a transaction no longer raises out of the `transaction` block. Active Record then skipped what else waited for the commit, such as jobs. The error is logged and reported to `Rails.error`
- `GraphQL::Transport::SSE::App` raises an error in a server that is neither Falcon nor Puma, as `WebSocket::App` does. Each open response kept a thread, so a few subscribers stopped the whole application
- A file that the `map` of an upload names in several places can be read in each of them. All but the first read an empty file, and Active Storage failed
- The errors for a batch without `max_batch_size:` and for a malformed upload say what is wrong instead of "Invalid GraphQL request"
- A client from another origin gets 403 with the text "This Origin is not in allowed_origins" instead of "Forbidden"
- A Rails application in Falcon with `isolation_level = :thread` gets an error. Clients served at the same time ran with each other's `CurrentAttributes`
- An `on_connect` that returns something else than a Hash, `false` or `nil`, and a schema with subscriptions but without the plugin, raise an error that says so
- WebSocket compression (permessage-deflate) is no longer negotiated. With the timers now in one task, an idle connection takes about 200 KB instead of 440 KB
- A WebSocket message takes one write to the network instead of two, and messages that wait together go out together, up to 16 KB. An SSE response sends the events that wait together, and the end of the response, in one write
- The result of a broadcast subscription is serialized once for all its subscribers
- Results are sent while those of the other subscribers are still being made. One event used to block the whole process until every subscriber without `broadcast: true` had its result
- Removing a subscription no longer takes time proportional to the subscribers of its topic
- A request whose `extensions` is not an object is invalid
- `trigger` raises for an object without a GlobalID or a JSON form. Subscribers used to receive the text `#<Post:0x...>` in its place
- `GraphQL::Transport::WebSocket::App` raises an error that names Falcon when another server runs it. It closed every connection with 1000
- A client that takes no data for `keepalive` + `pong_timeout` seconds is closed with 4408

### Fixed

- On Ruby 3.4, a server process with the Redis broker could stop forever when a mutation called `trigger` and the broker had to connect for it, as for the first event
- With `single_connection: true`, a stream stayed open without a client, and `on_disconnect` was not called, when the server stopped the request that reserved it
- In development with Rails 8.2, a request over SSE and a request that reloads the code could wait for each other forever
- In development with Rails 8.2, a change of the code no longer blocks every request for as long as a client has a subscription open. Rails now waits for all requests in progress before it reloads, and a subscription is one of them, so the connections close before that
- An unexpected error while the Redis or PostgreSQL broker connected, such as one of a `password:` proc, ended the listener, and the process received no events
- An error that a subscriber of the `broker.graphql_transport` event raised ended the listener, and the process received no more events
- When two schemas shared a broker, only the one that subscribed to a topic last got its events. The channels now have the name of the schema: `graphql-transport:event:<schema>:<topic>`
- With the Redis and PostgreSQL brokers, the first subscribers of a process missed the events of the moment until the broker had connected
- A `trigger` or a `subscription_scope` with a binary string, such as a request header, missed the subscribers when the text was not ASCII
- `trigger` inside a transaction of Active Record sends its event after the commit. Subscribers got the old values of an updated record and nothing for a new one, and also got events of changes that were rolled back
- `Rails.error`, and with it an error tracker, hears of an error that an update raises, and of an event whose record is gone. They were only logged, although the subscribers miss the event. The `deliver` event has the number of such subscribers as `failed`
- The `operation` event has the name of an operation also when the client sends no `operationName`, which it may leave out for a document with a single operation
- `allowed_origins:` given as a String allowed every origin that is a part of it. `"https://app.example.com"` let in `https://app.example.co`. The endpoints now refuse anything but an array of origins or `:any`
- Wrong values of the other options, such as `keepalive: "25"` or `allowed_operations: ["query"]`, raise an `ArgumentError` when the endpoint is built. They used to fail at a request, or to refuse every operation
- A WebSocket that breaks off within a frame, or while the server is writing, no longer logs a `NoMethodError`
- A request whose body the client cut off, or sent in damaged chunks, is answered with 400. It raised an error, which the server logged
- The first `trigger` after the server or a firewall closed the idle connection of the Redis or PostgreSQL broker raised an error and lost the event
- The process kept the topic of a subscription that calls `write_subscription` itself after the client had left, so its memory and the channels of the broker only grew
- Over SSE, a subscription that calls `write_subscription` itself stayed open when the server stopped or Rails reloaded code, so the client did not subscribe again
- The server logged a warning with a backtrace for every SSE response that it cut off, so one per client whenever it stopped or Rails reloaded code
- A broker whose connection died without a sign, as when the server's host disappears, received no more events. It now asks the server after 15 seconds without an event, and reconnects when no answer comes
- A WebSocket client whose connection was reset, for example because its process died, logged a warning with a backtrace. So did one that the server dropped because it did not answer
- Stopping the server's task while it closed a stream of the SSE single connection mode could leave subscriptions in memory
- A subscription still executing when its client disconnected could stay in memory for good, if the client had others and the broker took time to unsubscribe from them
- A client that disappeared while messages were queued for it could leave its connection, subscriptions and queue in memory for good
- With `broadcast: true`, an `unsubscribe` without a value ended the subscription of one client only
- A client that answered pings but took long to read what was queued was closed with 4408. Pings are now sent ahead of the queue
- `trigger` from a mutation raised `ThreadError` with the Redis and PostgreSQL brokers when the schema used `GraphQL::Dataloader` and another `trigger` was running
- A subscriber whose `max_outbox` was exceeded by a mutation in a schema with `GraphQL::Dataloader` kept the others from getting the event
- With the memory broker, a client that disconnected during its mutation kept the remaining subscribers from getting the event
- A close reason is cut to the 123 bytes that a close frame can hold
- `max_message_bytes` bounds the memory a message takes while it arrives, also when it is fragmented or compressed
- `max_outbox` had no effect on a client that stopped reading, because a queue in Falcon took every message
- A connection timed out with 4408 while `on_connect` was still running
- A subscription completed while the broker subscribed to its topic closed the connection with 4500
- The Redis broker stopped receiving events after Redis answered a reconnection with an error
- `connection_ack` and the close code could get lost when a connection ended early

## [0.1.0] - 2026-12-20

- Initial release

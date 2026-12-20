## [Unreleased]

## [0.1.0] - 2026-12-20

- graphql-transport-ws server for graphql-ruby schemas on Falcon (`GraphQL::Transport::WebSocket::App`): every message type and close code of the protocol, queries and mutations as well as subscriptions, conformance-tested with the graphql-ws 6.5.0 client
- `GraphQL::Transport::Subscriptions`, a `GraphQL::Subscriptions` subclass that keeps subscriptions in process memory and relays `trigger` through a broker
- Brokers: `Broker::Memory` for one process and `Broker::Redis` for several, with reconnection
- `on_connect` authentication, Origin check, `keepalive`/`pong_timeout`, and limits (`max_operations_per_connection`, `max_message_bytes`, `max_outbox`, `allowed_operations`)
- ActiveSupport::Notifications events: `connect`, `operation`, `deliver`, `disconnect` and `broker` under `.graphql_transport`

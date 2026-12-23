# frozen_string_literal: true

module GraphQL
  module Transport
    module Broker
      autoload :PostgreSQL, "graphql/transport/broker/postgresql"
      autoload :Redis, "graphql/transport/broker/redis"

      # Delivers serialized events between processes. Payloads are Strings.
      # Each channel has at most one handler: subscribing again replaces it.
      class Base
        def publish(channel, payload) = raise NotImplementedError
        def subscribe(channel, &) = raise NotImplementedError
        def unsubscribe(channel) = raise NotImplementedError
        def close = nil
      end
    end
  end
end

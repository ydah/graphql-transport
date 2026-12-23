# frozen_string_literal: true

require "console"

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

        private

        def dispatch(channel = nil, payload = nil)
          @handlers[channel]&.call(payload)
        rescue StandardError => e
          Console.error(self, "Handler for #{channel} failed", e)
        end
      end
    end
  end
end

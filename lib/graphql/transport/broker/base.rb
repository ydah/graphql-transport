# frozen_string_literal: true

require "console"

module GraphQL
  module Transport
    module Broker
      autoload :PostgreSQL, "graphql/transport/broker/postgresql"
      autoload :Redis, "graphql/transport/broker/redis"

      # Strings with the same bytes are different keys of a Hash when their encodings differ, and a server between the
      # processes does not keep the encoding.
      def self.utf8(string) = string.encoding == Encoding::UTF_8 ? string : string.dup.force_encoding(Encoding::UTF_8)

      # Delivers serialized events between processes. Payloads are Strings.
      # Each channel has at most one handler: subscribing again replaces it.
      class Base
        def publish(channel, payload) = raise NotImplementedError
        def subscribe(channel, &) = raise NotImplementedError
        def unsubscribe(channel) = raise NotImplementedError
        def close = nil

        # The block is called whenever events may have been lost.
        def on_reconnect(&block) = @on_reconnect = [*@on_reconnect, block]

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

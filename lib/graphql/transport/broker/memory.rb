# frozen_string_literal: true

module GraphQL
  module Transport
    module Broker
      # Single-process broker: publish calls the handler in the caller's fiber.
      class Memory < Base
        def initialize
          super
          @handlers = {}
        end

        def publish(channel, payload) = @handlers[channel]&.call(payload)
        def subscribe(channel, &handler) = @handlers[channel] = handler
        def unsubscribe(channel) = @handlers.delete(channel)
      end
    end
  end
end

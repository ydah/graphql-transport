# frozen_string_literal: true

require "async"

module GraphQL
  module Transport
    module Broker
      # Single-process broker.
      class Memory < Base
        def initialize
          super
          @handlers = {}
          @pending = {} # channel => the payloads its task has yet to deliver, in order
        end

        # In a reactor the events of a channel have a task of their own, because the caller's may be stopped halfway
        # through the subscribers when its client disconnects.
        def publish(channel, payload)
          return dispatch(channel, payload) unless Fiber.scheduler
          return unless @handlers.key?(channel)
          return @pending[channel] << payload if @pending.key?(channel)

          @pending[channel] = [payload]
          Async::Task.run(Fiber.scheduler) { deliver(channel) }
        end

        def subscribe(channel, &handler) = @handlers[channel] = handler
        def unsubscribe(channel) = @handlers.delete(channel)

        private

        def deliver(channel)
          while (payload = @pending[channel].shift)
            dispatch(channel, payload)
          end
        ensure
          @pending.delete(channel)
        end
      end
    end
  end
end

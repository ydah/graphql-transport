# frozen_string_literal: true

require "async"

module GraphQL
  module Transport
    module Broker
      # Single-process broker.
      class Memory < Base
        ALONE = "Clients miss the events of other processes, because the schema has no broker, and `falcon serve` " \
                "starts a process for every CPU. Pass `broker: GraphQL::Transport::Broker::Redis.new(url: ...)`, or " \
                "with `--count 1` `broker: GraphQL::Transport::Broker::Memory.new`"
        private_constant :ALONE

        # default is whether the application did not name a broker.
        def initialize(default: false)
          super()
          @warn = default
          @handlers = {}
          @pending = {} # channel => the payloads its task has yet to deliver, in order
          @in_reactor = false # whether the handlers have to be called in the reactor of this gem
        end

        # In a reactor the events of a channel have a task of their own, because the caller's may be stopped halfway
        # through the subscribers when its client disconnects.
        def publish(channel, payload)
          return Reactor.run { publish(channel, payload) } if @in_reactor && Reactor.elsewhere?
          return dispatch(channel, payload) unless Fiber.scheduler
          return unless @handlers.key?(channel)
          return @pending[channel] << payload if @pending.key?(channel)

          @pending[channel] = [payload]
          Async::Task.run(Fiber.scheduler) { deliver(channel) }
        end

        def subscribe(channel, &handler)
          warn_of_processes if @warn
          @in_reactor = Reactor.current?
          @handlers[channel] = handler
        end

        def unsubscribe(channel) = @handlers.delete(channel)

        private

        # Only `falcon serve` and `falcon host` load the container. The process cannot tell how many there are.
        def warn_of_processes
          @warn = false
          Console.warn(self, ALONE) if defined?(::Async::Container)
        end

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

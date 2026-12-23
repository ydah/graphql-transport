# frozen_string_literal: true

require "json"
require "protocol/http/body/readable"

module GraphQL
  module Transport
    module SSE
      # The response body that carries one operation's events, and the session Subscriptions delivers them to.
      # The server reads the next event once the network took the last one, so max_outbox bounds what a slow client
      # can make it hold.
      class Stream < ::Protocol::HTTP::Body::Readable
        class Aborted < GraphQL::Error; end

        KEEPALIVE = ":\n\n"
        COMPLETE = "event: complete\ndata: \n\n"

        def initialize(config, shutdown)
          super()
          @config = config
          @shutdown = shutdown
          @events = Thread::Queue.new
          @subscription_id = nil
          @aborted = nil
        end

        def open
          Stats.add(self)
          self
        end

        def operation_count = 1
        def outbox_size = @events.size

        def run(payload, context:, allowed:)
          context = context.merge(transport: { session: self, operation_id: nil })
          response = Execution.run(@config.schema, payload, context: context, allowed: allowed)
          deliver(nil, JSON.generate(response)) unless @subscription_id && response == { "data" => {} }
          complete unless @subscription_id
        end

        def bind_subscription(_operation_id, subscription_id)
          @subscription_id = subscription_id
          @shutdown.add(self)
        end

        def unbind_subscription(_operation_id, _subscription_id)
          @subscription_id = nil
          complete
        end

        def deliver(_operation_id, payload) = push("event: next\ndata: #{payload}\n\n")

        # The comment keeps proxies from timing out, and over HTTP/1 it is what reveals that the client has gone.
        def read
          event = @events.pop(timeout: (@config.keepalive if @config.keepalive.positive?))
          return event if event
          raise Aborted, @aborted if @aborted

          KEEPALIVE unless @events.closed?
        end

        def shut_down = abort_with("the server is stopping")

        # The server calls this when the response is over, whether it completed or the client went away.
        def close(_error = nil)
          @events.close
          Stats.delete(self)
          @shutdown.delete(self)
          @config.schema.subscriptions.delete_subscription(@subscription_id) if @subscription_id
        end

        private

        def push(event)
          return if @events.closed?
          return abort_with("the client reads too slowly") if @events.size >= @config.max_outbox

          @events << event
        end

        def complete
          return if @events.closed?

          @events << COMPLETE
          @events.close
          Stats.delete(self)
        end

        # Ends the response without its last chunk, so that the client sees a lost connection and not a completion.
        def abort_with(reason)
          @aborted = reason
          @events.clear
          close
        end
      end
    end
  end
end

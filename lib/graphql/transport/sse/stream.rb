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
        class Overflow < GraphQL::Error; end

        KEEPALIVE = ":\n\n"
        COMPLETE = "event: complete\ndata: \n\n"

        def initialize(config)
          super()
          @config = config
          @events = Thread::Queue.new
          @subscription_id = nil
          @overflowed = false
        end

        def run(payload, context:, allowed:)
          context = context.merge(transport: { session: self, operation_id: nil })
          response = Execution.run(@config.schema, payload, context: context, allowed: allowed)
          deliver(nil, JSON.generate(response)) unless @subscription_id && response == { "data" => {} }
          complete unless @subscription_id
        end

        def bind_subscription(_operation_id, subscription_id)
          @subscription_id = subscription_id
        end

        def unbind_subscription(_operation_id, _subscription_id)
          @subscription_id = nil
          complete
        end

        def deliver(_operation_id, payload)
          return if @events.closed?
          return overflow if @events.size >= @config.max_outbox

          @events << "event: next\ndata: #{payload}\n\n"
        end

        # The comment keeps proxies from timing out, and over HTTP/1 it is what reveals that the client has gone.
        def read
          event = @events.pop(timeout: (@config.keepalive if @config.keepalive.positive?))
          return event if event
          raise Overflow, "the client reads too slowly" if @overflowed

          KEEPALIVE unless @events.closed?
        end

        # The server calls this when the response is over, whether it completed or the client went away.
        def close(_error = nil)
          @events.close
          @config.schema.subscriptions.delete_subscription(@subscription_id) if @subscription_id
        end

        private

        def complete
          return if @events.closed?

          @events << COMPLETE
          @events.close
        end

        # Ends the response without its last chunk, so that the client sees a lost connection and not a completion.
        def overflow
          @overflowed = true
          @events.clear
          close
        end
      end
    end
  end
end

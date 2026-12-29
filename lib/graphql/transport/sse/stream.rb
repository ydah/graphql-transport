# frozen_string_literal: true

require "async"
require "json"
require "protocol/http/body/readable"

module GraphQL
  module Transport
    module SSE
      # The response body that carries one operation's events, and the session Subscriptions delivers them to.
      # The server reads the next event once the network took the last one, so max_outbox bounds what a slow client
      # can make it hold.
      class Stream < ::Protocol::HTTP::Body::Readable
        # Falcon cuts the connection for any exception, but logs a warning with a backtrace unless its task was stopped.
        class Aborted < Async::Stop; end

        ACCEPT = "text/event-stream"
        CONTENT_TYPE = "text/event-stream; charset=utf-8"
        KEEPALIVE = ":\n\n"
        COMPLETE = "event: complete\ndata: \n\n"

        # context is what on_connect returned.
        def initialize(config, shutdown, context)
          super()
          @config = config
          @shutdown = shutdown
          @context = context
          @events = Thread::Queue.new
          @subscription_id = nil
          @aborted = nil
          @started_at = now
          @revalidate_at = now + config.revalidate_every if config.revalidate_every
        end

        def open
          Stats.add(self)
          self
        end

        def operation_count = 1
        def outbox_size = @events.size
        def closed? = @events.closed?

        def run(payload, allowed:)
          context = @context.merge(transport: { session: self, operation_id: nil })
          response = Execution.run(@config, payload, context: context, allowed: allowed)
          deliver(nil, JSON.generate(response)) unless @subscription_id && response == { "data" => {} }
          complete unless @subscription_id
        end

        # Lets the application close the stream by the key it gives this context.
        def register(context)
          Connections.register(@config, self, context)
        end

        def bind_subscription(_operation_id, subscription_id)
          return if closed?

          @shutdown.add(self)
          @subscription_id = subscription_id
        end

        def unbind_subscription(_operation_id, _subscription_id)
          @subscription_id = nil
          complete
        end

        def deliver(_operation_id, payload) = push("event: next\ndata: #{payload}\n\n")

        # The server sends what it read once this is false, so that events waiting together go out together.
        def ready? = !@aborted && (closed? || !@events.empty?)

        # The comment keeps proxies from timing out, and over HTTP/1 it is what reveals that the client has gone.
        def read
          keepalive_at = now + @config.keepalive if @config.keepalive.positive?
          loop do
            revalidate if due?(@revalidate_at)
            event = pop_until([keepalive_at, @revalidate_at].compact.min)
            return event if event || @events.closed?
            return self.class::KEEPALIVE if due?(keepalive_at)
          end
        end

        def shut_down = abort_with("the server is stopping or reloading its code")
        def revoke = abort_with("the client's access was revoked")
        def interrupt = abort_with("the client may have missed events")

        # The server calls this when the response is over, whether it completed or the client went away.
        def close(_error = nil)
          @events.close
          Stats.delete(self)
          @shutdown.delete(self)
          release_all
        ensure
          report_disconnect
        end

        private

        # Both may wait for the broker, where the server may stop this task.
        def release_all
          @config.schema.subscriptions.delete_subscription(@subscription_id) if @subscription_id
        ensure
          Connections.forget(@config, self)
        end

        # Once, although the stream may be closed several times.
        def report_disconnect
          duration = now - (@started_at or return)
          @started_at = nil
          Instrumentation.instrument("disconnect", { transport: :sse, duration: duration, reason: @aborted })
          Execution.disconnect(@config, @context)
        end

        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        def contexts = [@context]

        def due?(time) = time && time <= now

        def pop_until(time)
          event = @events.pop(timeout: time && (time - now).clamp(0..))
          raise Aborted, @aborted if event.nil? && @aborted

          event
        end

        # A client that connects again is up to on_connect.
        def revalidate
          return @revalidate_at = nil if @events.closed? && @events.empty?

          @revalidate_at = now + @config.revalidate_every
          revoke unless contexts.all? do |context|
            Executor.wrap { @config.on_revalidate.call(context) }
          end
        rescue StandardError
          close
          raise
        end

        def push(event)
          return if @events.closed?
          return abort_with("the client reads too slowly") if @events.size >= @config.max_outbox

          @events << event
        end

        def complete
          return if @events.closed?

          @events << self.class::COMPLETE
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

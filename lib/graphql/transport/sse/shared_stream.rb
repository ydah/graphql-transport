# frozen_string_literal: true

module GraphQL
  module Transport
    module SSE
      # The response body of the "single connection mode": it carries the events of every operation a client runs.
      # It exists from the reservation on, and holds events until the client opens it.
      class SharedStream < Stream
        # One operation, and the session Subscriptions delivers its events to.
        class Operation
          attr_reader :id, :subscription_id
          attr_accessor :context # what on_connect returned for its request

          def initialize(stream, id)
            @stream = stream
            @id = id
          end

          def bind_subscription(_operation_id, subscription_id)
            @subscription_id = subscription_id
          end

          def unbind_subscription(_operation_id, _subscription_id)
            @subscription_id = nil
            @stream.finish(self)
          end

          def deliver(_operation_id, payload) = @stream.deliver(@id, payload)
        end

        def initialize(config, shutdown, context, &on_close)
          super(config, shutdown, context)
          @on_close = on_close
          @operations = {} # operation id => Operation
        end

        def operation_count = @operations.size
        def operation?(id) = @operations.key?(id)

        # Safari and Firefox report an open connection only once its first bytes arrive.
        def open
          @events << KEEPALIVE unless @events.closed?
          @shutdown.add(self)
          super
        end

        # Streams the results. Yields for the context, with the operation in the table already, so that the client can
        # stop it meanwhile. Returns false without a context, and the response when the operation did not run.
        def run(id, payload, allowed:)
          operation = @operations[id] = Operation.new(self, id)
          operation.context = yield or return false
          return unless running?(operation)

          response = execute(operation, payload, allowed)
          return response unless response.key?("data")

          respond(operation, response) if running?(operation)
          subscribed = operation.subscription_id
          nil
        ensure
          release(operation) unless subscribed && running?(operation)
        end

        def deliver(id, payload) = push(%(event: next\ndata: {"id":#{JSON.generate(id)},"payload":#{payload}}\n\n))

        # The server ended the operation.
        def finish(operation)
          return unless running?(operation)

          @operations.delete(operation.id)
          push("event: complete\ndata: #{JSON.generate({ id: operation.id })}\n\n")
        end

        # The client ended the operation, which may still be executing.
        def stop(id)
          operation = @operations[id] and release(operation)
        end

        def close(_error = nil)
          super
          @on_close.call
          @operations.values.each { |operation| release(operation) } # rubocop:disable Style/HashEachMethods
        end

        private

        # Each operation came in a request of its own, which may have authenticated somebody else.
        def contexts = [@context, *@operations.values.filter_map(&:context)].uniq

        def execute(operation, payload, allowed)
          context = operation.context.merge(transport: { session: operation, operation_id: operation.id })
          Execution.run(@config.schema, payload, context: context, allowed: allowed)
        end

        def respond(operation, response)
          unless operation.subscription_id && response == { "data" => {} }
            deliver(operation.id,
                    JSON.generate(response))
          end
          finish(operation) unless operation.subscription_id
        end

        def running?(operation) = @operations[operation.id].equal?(operation)

        def release(operation)
          @operations.delete(operation.id) if running?(operation)
          @config.schema.subscriptions.delete_subscription(operation.subscription_id) if operation.subscription_id
        end
      end
    end
  end
end

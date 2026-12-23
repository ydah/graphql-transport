# frozen_string_literal: true

require "async"
require "async/barrier"
require "console"

module GraphQL
  module Transport
    module WebSocket
      # One graphql-transport-ws connection: protocol state, the operation table and the outbox.
      class Session
        Operation = Struct.new(:task, :subscription_id)
        ALL_OPERATION_TYPES = %i[query mutation subscription].freeze
        CLOSE_TIMEOUT = 3 # seconds to wait for the client's close frame

        def initialize(socket, request, config)
          @socket = socket
          @request = request
          @config = config
          @outbox = Outbox.new(socket, max: config.max_outbox)
          @barrier = Async::Barrier.new
          @state = :awaiting_init # -> :connecting (on_connect runs) -> :acknowledged -> :closed
          @operations = {} # operation id => Operation
          @context = nil
          @close_code = nil
          @last_pong_at = nil
        end

        def run
          started_at = now
          writer = @barrier.async { @outbox.run }
          @barrier.async { expire_init }
          read_loop
        ensure
          code = @close_code
          release_operations
          close(1000, "Normal Closure")
          wait_for(writer)
          @barrier.stop
          Instrumentation.instrument("disconnect", { code: code, duration: now - started_at })
        end

        def push(message)
          return if @state == :closed
          return close(1013, "Try again later") if @outbox.full?

          @outbox.push(message)
        end

        def bind_subscription(operation_id, subscription_id)
          operation = @operations[operation_id] or return
          operation.subscription_id = subscription_id
        end

        # Called for every deleted subscription. Sends complete only when the server ended it
        # (unsubscribe in the subscription class); a client complete has already removed the operation.
        def unbind_subscription(operation_id, subscription_id)
          return unless @operations[operation_id]&.subscription_id == subscription_id

          @operations.delete(operation_id)
          push(id: operation_id, type: "complete")
        end

        private

        # Keeps reading after the server closed, until the client answers with its close frame.
        def read_loop
          while (frame = @socket.read)
            dispatch(frame) unless @state == :closed
          end
        rescue *Outbox::DISCONNECTED
          nil
        end

        def dispatch(frame)
          handle(Message.parse(frame, max_bytes: @config.max_message_bytes))
        rescue Message::Invalid => e
          close(4400, e.message)
        rescue StandardError => e
          Console.error(self, e)
          close(4500, "Internal server error")
        end

        def handle(message)
          case message["type"]
          when "connection_init" then connection_init(message)
          when "ping" then push({ type: "pong", payload: message["payload"] }.compact)
          when "pong" then @last_pong_at = now
          when "subscribe" then subscribe(message)
          when "complete" then complete(message)
          end
        end

        def connection_init(message)
          return close(4429, "Too many initialisation requests") unless @state == :awaiting_init

          @state = :connecting
          context = Instrumentation.instrument("connect") do |event|
            @config.on_connect.call(message["payload"], @request).tap do |result|
              event[:accepted] = result ? true : false
            end
          end
          return if @state == :closed
          return close(4403, "Forbidden") unless context

          @context = context
          @state = :acknowledged
          push(type: "connection_ack")
          @barrier.async { keepalive } if @config.keepalive.positive?
        end

        def subscribe(message)
          id = message["id"]
          return close(4401, "Unauthorized") unless @state == :acknowledged
          return close(4409, "Subscriber for #{id} already exists") if @operations.key?(id)
          if @operations.size >= @config.max_operations_per_connection
            return push(id: id, type: "error", payload: [{ message: "Too many operations" }])
          end

          # Registered before the task starts so that a second subscribe with this id gets 4409.
          operation = @operations[id] = Operation.new
          operation.task = @barrier.async { execute(id, operation, message["payload"]) }
        end

        def complete(message)
          operation = @operations.delete(message["id"]) or return
          if operation.subscription_id
            @config.schema.subscriptions.delete_subscription(operation.subscription_id)
          else
            operation.task&.stop
          end
        end

        def execute(id, operation, payload)
          if (type = disallowed_operation_type(payload))
            @operations.delete(id)
            return push(id: id, type: "error", payload: [{ message: "#{type} operations are not allowed" }])
          end

          result = run_query(id, payload)
          return unless @operations[id].equal?(operation)

          respond(id, operation, result.to_h)
        rescue StandardError => e
          Console.error(self, e)
          close(4500, "Internal server error")
        end

        def run_query(id, payload)
          Instrumentation.instrument("operation", { operation_name: payload["operationName"] }) do |event|
            @config.schema.execute(
              payload["query"],
              variables: payload["variables"],
              operation_name: payload["operationName"],
              context: @context.merge(transport: { session: self, operation_id: id })
            ).tap { |result| event[:operation_type] = result.query.selected_operation&.operation_type }
          end
        end

        def respond(id, operation, response)
          if response.key?("errors") && !response.key?("data")
            @operations.delete(id)
            push(id: id, type: "error", payload: response["errors"])
          elsif operation.subscription_id
            push(id: id, type: "next", payload: response) unless response == { "data" => {} }
          else
            @operations.delete(id)
            push(id: id, type: "next", payload: response)
            push(id: id, type: "complete")
          end
        end

        def disallowed_operation_type(payload)
          allowed = @config.allowed_operations
          return if (ALL_OPERATION_TYPES - allowed).empty?

          query = GraphQL::Query.new(@config.schema, payload["query"], operation_name: payload["operationName"])
          type = query.selected_operation&.operation_type
          type if type && !allowed.include?(type.to_sym)
        end

        def expire_init
          sleep @config.connection_init_timeout
          close(4408, "Connection initialisation timeout") if @state == :awaiting_init
        end

        def keepalive
          loop do
            sleep @config.keepalive
            pinged_at = now
            push(type: "ping")
            next unless @config.pong_timeout.positive?

            sleep @config.pong_timeout
            return close(4408, "Pong timeout") unless @last_pong_at && @last_pong_at >= pinged_at
          end
        end

        def release_operations
          operations = @operations.values
          @operations.clear
          operations.each do |operation|
            operation.task&.stop
            @config.schema.subscriptions.delete_subscription(operation.subscription_id) if operation.subscription_id
          end
        end

        def close(code, reason)
          return if @state == :closed

          @state = :closed
          @close_code = code
          @outbox.close(code, reason)
          @barrier.async { drop_unresponsive_client }
        end

        def drop_unresponsive_client
          sleep CLOSE_TIMEOUT
          @socket.close
        end

        # The outbox only has the close frame left to write, but a peer that stopped reading could block it forever.
        def wait_for(writer)
          Async::Task.current.with_timeout(5) { writer.wait }
        rescue Async::TimeoutError
          nil
        end

        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end

# frozen_string_literal: true

require "async"
require "async/barrier"
require "console"

module GraphQL
  module Transport
    module WebSocket
      # One graphql-transport-ws connection: protocol state, the operation table and the outbox.
      class Session
        CLOSE_TIMEOUT = 3 # seconds to wait for the client's close frame
        MAX_REASON_BYTES = 123 # what a close frame can hold

        def initialize(socket, request, config)
          @socket = socket
          @request = request
          @config = config
          @outbox = Outbox.new(socket, max: config.max_outbox)
          @state = :awaiting_init # -> :connecting (on_connect runs) -> :acknowledged -> :closed
          @operations = {} # operation id => Operation
          @context = nil
          @close_code = nil
          @timers = { expire_init: now + config.connection_init_timeout } # method => when to call it
          @pinged_at = @last_pong_at = @revalidation = nil
        end

        def run
          @started_at = now
          # Not the caller's task, which may be another session's, or none in a fiber of GraphQL::Dataloader.
          @barrier = Async::Barrier.new(parent: Async::Task.current)
          Stats.add(self)
          @writer = @barrier.async { write_outbox }
          read_loop
        ensure
          clean_up_in_own_task
        end

        def shut_down = close(1001, "Going away")
        def revoke = close(4403, "Forbidden")
        def interrupt = close(1012, "Service restart")
        def closed? = @state == :closed
        def operation_count = @operations.size
        def outbox_size = @outbox.size

        # payload is JSON text, which subscribers of a broadcast share.
        def deliver(operation_id, payload)
          write(%({"id":#{JSON.generate(operation_id)},"type":"next","payload":#{payload}}))
        end

        def running?(operation) = @operations[operation.id].equal?(operation)

        # Called for every deleted subscription. Sends complete only when the server ended it
        # (unsubscribe in the subscription class); a client complete has already removed the operation.
        def finish(operation)
          return unless running?(operation)

          @operations.delete(operation.id)
          push(id: operation.id, type: "complete")
        end

        private

        # The server may stop the session's task. And when the socket was closed during a read, Ruby raises in that task
        # a second time, after the read; the cleaning goes on without it.
        def clean_up_in_own_task
          Async::Task.run(Fiber.scheduler) { clean_up }.wait
        rescue IOError
          nil
        end

        def clean_up
          code = @close_code
          Connections.forget(@config, self)
          release_operations
          close(1000, "Normal Closure")
          wait_for_writer
        ensure
          @barrier.stop
          Stats.delete(self)
          Instrumentation.instrument("disconnect", { transport: :websocket, code: code, duration: now - @started_at })
          Execution.disconnect(@config, @context)
        end

        def push(message) = write(JSON.generate(message))

        def write(text)
          return if @state == :closed
          return close(1013, "Try again later") if @outbox.full?

          @outbox.push(text)
        end

        # In its own task, because the writer calls this and on_revalidate may take long.
        def revalidate
          @timers[:revalidate] = now + @config.revalidate_every
          return if @revalidation&.running?

          @revalidation = @barrier.async do
            revoke unless Executor.wrap { @config.on_revalidate.call(@context) }
          rescue StandardError => e
            fail_with(e)
          end
        end

        def fail_with(error)
          Console.error(self, error)
          close(4500, "Internal server error")
        end

        # Keeps reading after the server closed, until the client answers with its close frame.
        def read_loop
          loop do
            frame = @socket.read or break
            dispatch(Message.parse(frame)) unless @state == :closed
          rescue Message::Invalid => e
            close(4400, e.message)
          end
        rescue *Outbox::DISCONNECTED
          nil
        end

        def dispatch(message)
          handle(message)
        rescue StandardError => e
          fail_with(e)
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
          @context = Instrumentation.instrument("connect", { transport: :websocket }) do |event|
            Execution.connect(@config, message["payload"], @request).tap do |result|
              event[:accepted] = result ? true : false
            end
          end
          Connections.register(@config, self, @context) if @context
          return if @state == :closed
          return revoke unless @context

          @state = :acknowledged
          start_timers
          push(type: "connection_ack")
          # Lets the writer pick up the timers and send this before the client's next message can close the connection.
          Async::Task.current.yield
        end

        def subscribe(message)
          id = message["id"]
          return close(4401, "Unauthorized") unless @state == :acknowledged
          return close(4409, "Subscriber for #{id} already exists") if @operations.key?(id)
          if @operations.size >= @config.max_operations_per_connection
            return push(id: id, type: "error", payload: [{ message: "Too many operations" }])
          end

          # Registered before the task starts so that a second subscribe with this id gets 4409.
          operation = @operations[id] = Operation.new(self, id)
          operation.task = @barrier.async { execute(operation, message["payload"]) }
        end

        def complete(message)
          operation = @operations.delete(message["id"]) or return
          if operation.subscription_id
            @config.schema.subscriptions.delete_subscription(operation.subscription_id)
          else
            operation.task&.stop
          end
        end

        def execute(operation, payload)
          context = @context.merge(transport: { session: operation, operation_id: operation.id })
          response = Execution.run(@config, payload, context: context, allowed: @config.allowed_operations)
          respond(operation, response) if running?(operation)
        rescue StandardError => e
          fail_with(e)
        end

        def respond(operation, response)
          id = operation.id
          if response.key?("errors") && !response.key?("data")
            @operations.delete(id)
            push(id: id, type: "error", payload: response["errors"])
          elsif operation.subscription_id
            deliver(id, JSON.generate(response)) unless response == { "data" => {} }
          else
            @operations.delete(id)
            deliver(id, JSON.generate(response))
            push(id: id, type: "complete")
          end
        end

        # A client that takes nothing for this long could not have answered a ping in time either.
        def write_outbox
          write_timeout = @config.keepalive + @config.pong_timeout if @config.pong_timeout.positive?
          @outbox.run(write_timeout: write_timeout) { run_timers }
        rescue Async::TimeoutError
          close(4408, "Pong timeout")
          @socket.close(4408, "Pong timeout")
        end

        # Returns the seconds until the next timer.
        def run_timers
          time = now
          @timers.select { |_, at| at <= time }.each_key do |name|
            @timers.delete(name)
            send(name)
          end
          (@timers.values.min - now).clamp(0..) if @timers.any? && @state != :closed
        end

        def start_timers
          @timers[:send_ping] = now + @config.keepalive if @config.keepalive.positive?
          @timers[:revalidate] = now + @config.revalidate_every if @config.revalidate_every
        end

        def expire_init
          close(4408, "Connection initialisation timeout") if @state == :awaiting_init
        end

        # Ahead of the queue, so that a client that takes long to read it is not taken for a dead one.
        def send_ping
          @pinged_at = now # before the write, as the pong may arrive before that returns
          @outbox.write(JSON.generate(type: "ping"))
          if @config.pong_timeout.positive?
            @timers[:check_pong] = now + @config.pong_timeout
          else
            @timers[:send_ping] = now + @config.keepalive
          end
        end

        def check_pong
          return close(4408, "Pong timeout") unless @last_pong_at && @last_pong_at >= @pinged_at

          @timers[:send_ping] = now + @config.keepalive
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

          reason = reason.byteslice(0, MAX_REASON_BYTES).scrub("")
          @state = :closed
          @close_code = code
          @outbox.close(code, reason)
          @barrier.async { drop_unresponsive_client(code, reason) }
        end

        # The writer may not have got to the close frame, so this sends the code as well.
        def drop_unresponsive_client(code, reason)
          sleep CLOSE_TIMEOUT
          @writer.stop # it may hold the stream's write lock
          @socket.close(code, reason)
        end

        # The outbox only has the close frame left to write, but a peer that stopped reading could block it forever.
        def wait_for_writer
          Async::Task.current.with_timeout(5) { @writer.wait }
        rescue Async::TimeoutError
          nil
        end

        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end

# frozen_string_literal: true

require "async"
require "securerandom"

module GraphQL
  module Transport
    module SSE
      # The "single connection mode" of the graphql-sse protocol: PUT reserves a stream and returns its token, GET opens
      # it, POST runs an operation whose results it carries, and DELETE ends an operation.
      # The streams live in this process, so every request of a client has to reach the same one.
      class SingleConnection
        include Endpoint

        RESERVATION_TIMEOUT = 30 # seconds a client may take to open the stream it reserved

        def initialize(config, shutdown)
          @config = config
          @shutdown = shutdown
          @reserved = {} # token => [SharedStream, when the reservation expires], oldest first
          @open = {} # token => SharedStream
          @expiry = nil # the task that closes the streams nobody opened
        end

        def handles?(request) = request.put? || request.delete? || !token(request).nil?

        def call(request)
          return reserve(request) if request.put?

          token = token(request)
          stream = @open[token] || @reserved[token]&.first or return failure(404, "Stream not found")
          return stream_events(token, stream) if request.get?
          return stop(request, stream) if request.delete?

          run(request, stream)
        end

        private

        # An EventSource cannot send headers.
        def token(request)
          request.get_header("HTTP_X_GRAPHQL_EVENT_STREAM_TOKEN") || query_parameter(request, "token")
        end

        def query_parameter(request, name)
          value = request.GET[name]
          value if value.is_a?(String)
        rescue *INVALID_QUERY
          nil
        end

        def reserve(request)
          context = SSE.connect(@config, request) or return text_response(403, "Forbidden")
          token = SecureRandom.urlsafe_base64(32)
          stream = SharedStream.new(@config, @shutdown, context) do
            @reserved.delete(token)
            @open.delete(token)
          end
          @reserved[token] = [stream, now + RESERVATION_TIMEOUT]
          @shutdown.add(stream)
          expire_reservations unless @expiry
          stream.register(context)
          response = text_response(201, token, "cache-control" => "no-store")
        ensure
          stream&.close unless response # the server stopped the request, and the client has no token
        end

        def stream_events(token, stream)
          return failure(409, "Stream already open") if @open.key?(token)

          @reserved.delete(token)
          @open[token] = stream
          [200, App::HEADERS.dup, stream.open]
        end

        def stop(request, stream)
          id = query_parameter(request, "operationId") or return failure(400, "Operation ID is missing")
          stream.stop(id)
          text_response(200, "")
        end

        def run(request, stream)
          with_payload(request) do |payload|
            next failure(400, "Invalid GraphQL request") unless payload

            id = payload.dig("extensions", "operationId")
            next failure(400, "Operation ID is missing") unless Execution.text?(id) && !id.empty?

            refuse_operation(stream, id) || execute(stream, id, payload, request)
          end
        end

        # The stream may have closed while the body was read.
        def refuse_operation(stream, id)
          return failure(404, "Stream not found") if stream.closed?
          return failure(409, "Operation with ID already exists") if stream.operation?(id)

          failure(429, "Too many operations") if stream.operation_count >= @config.max_operations_per_connection
        end

        def execute(stream, id, payload, request)
          response = stream.run(id, payload, allowed: @config.allowed_operations) do
            Execution.connect(@config, nil, request)
          end
          return text_response(403, "Forbidden") if response == false

          response ? json_response(400, response) : text_response(202, "")
        end

        def failure(status, message) = json_response(status, { errors: [{ message: message }] })

        def json_response(status, body)
          [status, { "content-type" => "application/json; charset=utf-8" }, [JSON.generate(body)]]
        end

        # Not a child of the request's task, which ends before.
        def expire_reservations
          Async::Task.run(Fiber.scheduler, transient: true, annotation: "graphql-transport reservations") do |task|
            @expiry = task
            while (stream, expires_at = @reserved.first&.last)
              left = expires_at - now
              left.positive? ? sleep(left) : stream.close
            end
          ensure
            @expiry = nil
          end
        end

        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end

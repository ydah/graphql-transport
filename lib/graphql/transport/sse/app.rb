# frozen_string_literal: true

require "async"
require "rack"

module GraphQL
  module Transport
    # GraphQL over Server-Sent Events. In the "distinct connections mode" of the graphql-sse protocol one request runs
    # one operation, and its response streams the results. SingleConnection adds the other mode, and MultipartStream
    # another format for the results.
    module SSE
      Config = Data.define(
        :schema, :allowed_origins, :on_connect, :keepalive, :max_message_bytes, :max_outbox, :allowed_operations,
        :single_connection, :max_operations_per_connection, :revalidate_every, :on_revalidate,
        :persisted_documents, :persisted_documents_only, :validate_persisted_once, :register_document,
        :on_disconnect, :connection_key
      ) do
        def initialize(
          schema:, allowed_origins:, on_connect: ->(_payload, _request) { {} }, keepalive: 25,
          max_message_bytes: 64 * 1024, max_outbox: 1000, allowed_operations: Execution::OPERATION_TYPES,
          single_connection: false, max_operations_per_connection: 100, revalidate_every: nil, on_revalidate: nil,
          persisted_documents: nil, persisted_documents_only: false, validate_persisted_once: false,
          register_document: nil, on_disconnect: nil, connection_key: nil
        )
          super
          Options.verify!(to_h)
        end
      end

      def self.connect(config, request)
        Instrumentation.instrument("connect", { transport: :sse }) do |event|
          Execution.connect(config, nil, request).tap { |result| event[:accepted] = result ? true : false }
        end
      end

      class App
        include Endpoint

        HEADERS = {
          "content-type" => Stream::CONTENT_TYPE,
          "cache-control" => "no-cache, no-transform", # no-transform keeps Rack::Deflater from buffering
          "x-accel-buffering" => "no" # the same for nginx
        }.freeze

        def initialize(**)
          @config = Config.new(**)
          @shutdown = Shutdown.new
          @single_connection = SingleConnection.new(@config, @shutdown) if @config.single_connection
          @methods = @single_connection ? %w[GET POST PUT DELETE] : %w[GET POST]
        end

        def call(env)
          request = Rack::Request.new(env)
          refusal = refuse(request, methods: @methods) and return refusal

          in_reactor(env) { Executor.application ? respond_in_own_task(request) : respond(request) }
        end

        private

        # Rails' executor ends for the request's task only with the response. Until then it would keep the database
        # connections and CurrentAttributes of on_connect and of the operation.
        def respond_in_own_task(request)
          task = Async(finished: Async::Condition.new) { respond(request) }
          response = Executor.await { task.wait }
        ensure
          abandon(task) if task && !response
        end

        # The server stopped the request, perhaps when its response existed already but had not been handed over.
        def abandon(task)
          task.stop
          body = task.result.last if task.completed?
          body.close if body.respond_to?(:close)
        end

        def respond(request)
          return @single_connection.call(request) if @single_connection&.handles?(request)

          accept = request.get_header("HTTP_ACCEPT").to_s
          format = [Stream, MultipartStream].find { |stream| accept.match?(stream::ACCEPT) }
          return text_response(406, "Only #{Stream::ACCEPT} is available") unless format

          with_payload(request) do |payload|
            next text_response(400, "Invalid GraphQL request") unless payload

            context = SSE.connect(@config, request) or next text_response(403, "Forbidden")
            [200, { **HEADERS, "content-type" => format::CONTENT_TYPE }, stream(format, request, payload, context)]
          end
        end

        def stream(format, request, payload, context)
          stream = format.new(@config, @shutdown, context).open
          stream.register(context)
          stream.run(payload, allowed: allowed_operations(request))
          ready = stream
        ensure
          stream.close unless ready
        end
      end
    end
  end
end

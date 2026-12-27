# frozen_string_literal: true

require "async"
require "rack"

module GraphQL
  module Transport
    # GraphQL over Server-Sent Events. In the "distinct connections mode" of the graphql-sse protocol one request runs
    # one operation, and its response streams the results. SingleConnection adds the other mode.
    module SSE
      CONTENT_TYPE = "text/event-stream"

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
          "content-type" => "#{CONTENT_TYPE}; charset=utf-8",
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

          refusal = refuse_accept(request) and return refusal

          with_payload(request) do |payload|
            next text_response(400, "Invalid GraphQL request") unless payload

            context = SSE.connect(@config, request) or next text_response(403, "Forbidden")
            [200, HEADERS.dup, stream(request, payload, context)]
          end
        end

        # A page of another site cannot send this Accept without a CORS request, which carries an Origin.
        def refuse_accept(request)
          return if request.get_header("HTTP_ACCEPT").to_s.include?(CONTENT_TYPE)

          text_response(406, "Only #{CONTENT_TYPE} is available")
        end

        def stream(request, payload, context)
          stream = Stream.new(@config, @shutdown, context).open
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

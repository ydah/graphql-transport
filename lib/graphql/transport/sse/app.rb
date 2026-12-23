# frozen_string_literal: true

require "json"
require "rack"

module GraphQL
  module Transport
    # GraphQL over Server-Sent Events, in the "distinct connections mode" of the graphql-sse protocol: one request
    # runs one operation, and its response streams the results.
    module SSE
      CONTENT_TYPE = "text/event-stream"

      Config = Data.define(
        :schema, :allowed_origins, :on_connect, :keepalive, :max_message_bytes, :max_outbox, :allowed_operations
      ) do
        def initialize(
          schema:, allowed_origins:, on_connect: ->(_payload, _request) { {} }, keepalive: 25,
          max_message_bytes: 64 * 1024, max_outbox: 1000, allowed_operations: Execution::OPERATION_TYPES
        )
          super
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
        end

        def call(env)
          request = Rack::Request.new(env)
          refusal = refuse(request) and return refusal

          body = read_body(request)
          if body.bytesize > @config.max_message_bytes
            return text_response(413, "Request exceeds #{@config.max_message_bytes} bytes")
          end

          payload = parse(request, body)
          return text_response(400, "Invalid GraphQL request") unless Execution.request?(payload)

          context = @config.on_connect.call(nil, request) or return text_response(403, "Forbidden")
          [200, HEADERS.dup, stream(request, payload, context)]
        end

        private

        # A page of another site can send neither this Accept nor this Content-Type without a CORS request, which
        # carries an Origin.
        def refuse(request)
          if !origin_allowed?(request.get_header("HTTP_ORIGIN"))
            text_response(403, "Forbidden")
          elsif !request.get? && !request.post?
            text_response(405, "Method not allowed", "allow" => "GET, POST")
          elsif !request.get_header("HTTP_ACCEPT").to_s.include?(CONTENT_TYPE)
            text_response(406, "Only #{CONTENT_TYPE} is available")
          elsif request.post? && request.media_type != "application/json"
            text_response(415, "Content-Type must be application/json")
          end
        end

        # One byte more than allowed is enough to tell that the body is too large.
        def read_body(request)
          String.new((request.body.read(@config.max_message_bytes + 1) if request.post?).to_s, encoding: "UTF-8")
        end

        def parse(request, body)
          return (JSON.parse(body) if body.valid_encoding?) if request.post?

          query, operation_name, variables = request.GET.values_at("query", "operationName", "variables")
          { "query" => query, "operationName" => operation_name, "variables" => variables && JSON.parse(variables) }
        rescue JSON::ParserError, Rack::QueryParser::InvalidParameterError, Rack::QueryParser::ParameterTypeError,
               Rack::QueryParser::ParamsTooDeepError
          nil
        end

        # A GET must not change anything, so it cannot run a mutation.
        def stream(request, payload, context)
          allowed = @config.allowed_operations - (request.get? ? %i[mutation] : [])
          stream = Stream.new(@config, @shutdown)
          stream.run(payload, context: context, allowed: allowed)
          ready = stream
        ensure
          stream.close unless ready
        end
      end
    end
  end
end

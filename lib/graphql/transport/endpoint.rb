# frozen_string_literal: true

require "json"
require "rack"
require "stringio"

module GraphQL
  module Transport
    # What the Rack endpoints share. Expects their Config in @config.
    module Endpoint
      INVALID_QUERY = [Rack::QueryParser::InvalidParameterError, Rack::QueryParser::ParameterTypeError,
                       Rack::QueryParser::ParamsTooDeepError].freeze

      # What a browser shows a developer whose own origin is missing. The refusal of on_connect only says "Forbidden".
      ORIGIN_REFUSED = "This Origin is not in allowed_origins"

      private

      # Another server would give every connection a thread for as long as it is open, and soon have none left.
      def verify_falcon!
        return if Async::Task.current?

        raise GraphQL::Error, "#{self.class} needs Falcon, and another server runs this application. " \
                              "In Rails, start it with: bin/rails server -u falcon"
      end

      # Middleware such as Rails' may modify the response, so it must not be shared.
      def text_response(status, body, headers = {}) = [status, { "content-type" => "text/plain", **headers }, [body]]

      # Browsers always send Origin with a WebSocket upgrade and with a cross-origin fetch or EventSource. Requests
      # without it are same-origin or not from a browser, so cross-site request forgery does not apply to them.
      def origin_allowed?(origin)
        origin.nil? || @config.allowed_origins == :any || @config.allowed_origins.include?(origin)
      end

      # The rest is for the endpoints that take the operation in a request of its own.

      # A page of another site cannot send this Content-Type without a CORS request, which carries an Origin.
      def refuse(request, methods: %w[GET POST], types: %w[application/json])
        if !origin_allowed?(request.get_header("HTTP_ORIGIN"))
          text_response(403, ORIGIN_REFUSED)
        elsif !methods.include?(request.request_method)
          text_response(405, "Method not allowed", "allow" => methods.join(", "))
        elsif request.post? && !types.include?(request.media_type)
          text_response(415, "Content-Type must be #{types.join(" or ")}")
        end
      end

      # Yields the GraphQL request, or nil when it is not one.
      def with_payload(request)
        body = read_body(request)
        if body.bytesize > @config.max_message_bytes
          return text_response(413, "Request exceeds #{@config.max_message_bytes} bytes")
        end

        payload = parse(request, body)
        yield (payload if request?(payload))
      end

      def request?(payload) = Execution.request?(payload)

      # A GET must not change anything, so it cannot run a mutation.
      def allowed_operations(request) = @config.allowed_operations - (request.get? ? %i[mutation] : [])

      # One byte more than allowed is enough to tell that the body is too large. The body goes back into the request for
      # middleware: Rails reads it to report an error, and would report an empty one as a bad request instead.
      def read_body(request)
        body = (request.body&.read(@config.max_message_bytes + 1) if request.post?).to_s
        request.set_header("rack.input", StringIO.new(body)) if request.post?
        String.new(body, encoding: "UTF-8")
      rescue EOFError, Errno::ECONNRESET, ::Protocol::HTTP::Error
        "" # cut off by the client, or not in the chunks it announced; the answer is that of an invalid request
      end

      def parse(request, body)
        return (JSON.parse(body) if body.valid_encoding?) if request.post?

        payload = request.GET.slice("query", "operationName", "documentId")
        payload.merge(request.GET.slice("variables", "extensions").transform_values { |json| JSON.parse(json) })
      rescue JSON::ParserError, TypeError, *INVALID_QUERY
        nil
      end
    end
  end
end

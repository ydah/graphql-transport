# frozen_string_literal: true

require "json"
require "rack"

module GraphQL
  module Transport
    # GraphQL over HTTP: one request runs one query or mutation and gets one JSON response. Needs no Async reactor.
    module HTTP
      JSON_TYPE = "application/json"
      RESPONSE_TYPE = "application/graphql-response+json"

      Config = Data.define(:schema, :allowed_origins, :on_connect, :max_message_bytes, :allowed_operations) do
        def initialize(schema:, allowed_origins:, on_connect: ->(_payload, _request) { {} },
                       max_message_bytes: 64 * 1024, allowed_operations: %i[query mutation])
          raise ArgumentError, "subscriptions need a WebSocket or SSE" if allowed_operations.include?(:subscription)

          super
        end
      end

      class App
        include Endpoint

        def initialize(**)
          @config = Config.new(**)
        end

        def call(env)
          request = Rack::Request.new(env)
          type = response_type(request.get_header("HTTP_ACCEPT"))
          refusal = refuse(request) ||
                    (text_response(406, "Only #{RESPONSE_TYPE} and #{JSON_TYPE} are available") unless type)
          return refusal if refusal

          with_payload(request) do |payload|
            next respond(type, 400, error("Invalid GraphQL request")) unless payload

            context = @config.on_connect.call(nil, request) or next text_response(403, "Forbidden")
            execute(request, type, payload, context)
          end
        end

        private

        # A client that does not name graphql-response+json may be an old one, which expects JSON with status 200.
        def response_type(accept)
          return JSON_TYPE if accept.to_s.strip.empty?

          accepted = Rack::Utils.q_values(accept)
          json = accepted.filter_map { |range, quality| quality if Rack::Mime.match?(JSON_TYPE, range) }.max.to_f
          response = accepted.to_h.fetch(RESPONSE_TYPE, 0)
          return RESPONSE_TYPE if response.positive? && response >= json

          JSON_TYPE if json.positive?
        end

        def execute(request, type, payload, context)
          operation = Execution.disallowed_type(@config.schema, payload, allowed_operations(request))
          if operation == "mutation" && request.get?
            return respond(type, 405, error("A mutation needs a POST request"), "allow" => "POST")
          end

          result = if operation then Execution.not_allowed(operation)
                   else Execution.run(@config.schema, payload, context: context)
                   end
          respond(type, type == RESPONSE_TYPE && !result.key?("data") ? 400 : 200, result)
        end

        def error(message) = { "errors" => [{ "message" => message }] }

        def respond(type, status, result, headers = {})
          [status, { "content-type" => "#{type}; charset=utf-8", "vary" => "Accept", **headers },
           [JSON.generate(result)]]
        end
      end
    end
  end
end

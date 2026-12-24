# frozen_string_literal: true

require "json"
require "rack"

module GraphQL
  module Transport
    # GraphQL over HTTP: one request runs one query or mutation and gets one JSON response. Needs no Async reactor.
    module HTTP
      JSON_TYPE = "application/json"
      RESPONSE_TYPE = "application/graphql-response+json"

      UPLOAD_TYPE = "multipart/form-data"
      PREFLIGHT_HEADERS = %w[HTTP_GRAPHQL_REQUIRE_PREFLIGHT HTTP_APOLLO_REQUIRE_PREFLIGHT].freeze

      Config = Data.define(:schema, :allowed_origins, :on_connect, :max_message_bytes, :max_upload_bytes,
                           :allowed_operations, :persisted_documents, :persisted_documents_only) do
        def initialize(schema:, allowed_origins:, on_connect: ->(_payload, _request) { {} },
                       max_message_bytes: 64 * 1024, max_upload_bytes: nil, allowed_operations: %i[query mutation],
                       persisted_documents: nil, persisted_documents_only: false)
          PersistedDocuments.verify!(persisted_documents, persisted_documents_only)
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
          refusal = refuse(request, types: [JSON_TYPE, *(UPLOAD_TYPE if @config.max_upload_bytes)]) ||
                    refuse_form(request) || (not_acceptable unless type)
          return refusal if refusal

          upload?(request) ? upload(request, type) : run(request, type)
        end

        private

        def run(request, type)
          with_payload(request) do |payload|
            next respond(type, 400, error("Invalid GraphQL request")) unless payload

            context = @config.on_connect.call(nil, request) or next text_response(403, "Forbidden")
            execute(request, type, payload, context)
          end
        end

        def not_acceptable = text_response(406, "Only #{RESPONSE_TYPE} and #{JSON_TYPE} are available")

        # A client that does not name graphql-response+json may be an old one, which expects JSON with status 200.
        def response_type(accept)
          return JSON_TYPE if accept.to_s.strip.empty?

          accepted = Rack::Utils.q_values(accept)
          json = accepted.filter_map { |range, quality| quality if Rack::Mime.match?(JSON_TYPE, range) }.max.to_f
          response = accepted.to_h.fetch(RESPONSE_TYPE, 0)
          return RESPONSE_TYPE if response.positive? && response >= json

          JSON_TYPE if json.positive?
        end

        def upload?(request) = request.post? && request.media_type == UPLOAD_TYPE

        # A page of another site can send a form without a CORS request, but not with a header of its own.
        def refuse_form(request)
          return if !upload?(request) || PREFLIGHT_HEADERS.any? { |name| request.get_header(name) }

          text_response(400, "#{UPLOAD_TYPE} needs the header GraphQL-Require-Preflight")
        end

        # on_connect runs before the files are read, so that only clients it accepts can send large requests.
        def upload(request, type)
          context = @config.on_connect.call(nil, request) or return text_response(403, "Forbidden")
          files = []
          begin
            payload = Multipart.parse(request, files, max_upload_bytes: @config.max_upload_bytes,
                                                      max_message_bytes: @config.max_message_bytes)
          rescue Multipart::TooLarge
            return text_response(413, "Request exceeds #{@config.max_upload_bytes} bytes, " \
                                      "or #{@config.max_message_bytes} without its files")
          end
          return respond(type, 400, error("Invalid GraphQL request")) unless Execution.request?(payload)

          execute(request, type, payload, context)
        ensure
          files&.each(&:close!)
        end

        def execute(request, type, payload, context)
          result = Execution.run(@config, payload, context: context, allowed: allowed_operations(request)) do |refused|
            next unless refused == "mutation" && request.get?

            return respond(type, 405, error("A mutation needs a POST request"), "allow" => "POST")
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

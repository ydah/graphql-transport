# frozen_string_literal: true

require "rack"
require "async/websocket/adapters/rack"

module GraphQL
  module Transport
    module WebSocket
      PROTOCOL = "graphql-transport-ws"

      Config = Data.define(
        :schema, :allowed_origins, :on_connect, :connection_init_timeout, :keepalive, :pong_timeout,
        :max_operations_per_connection, :max_message_bytes, :max_outbox, :allowed_operations, :revalidate_every,
        :on_revalidate
      ) do
        def initialize(
          schema:, allowed_origins:, on_connect: ->(_payload, _request) { {} }, connection_init_timeout: 3,
          keepalive: 25, pong_timeout: 10, max_operations_per_connection: 100, max_message_bytes: 64 * 1024,
          max_outbox: 1000, allowed_operations: Execution::OPERATION_TYPES, revalidate_every: nil, on_revalidate: nil
        )
          raise ArgumentError, "revalidate_every needs on_revalidate" if revalidate_every && !on_revalidate

          super
        end
      end

      # Rack endpoint: checks the Origin, upgrades to graphql-transport-ws and runs a Session.
      class App
        def initialize(**)
          @config = Config.new(**)
        end

        def call(env)
          return text_response(403, "Forbidden") unless origin_allowed?(env["HTTP_ORIGIN"])

          unless Async::WebSocket::Adapters::Rack.websocket?(env)
            return text_response(426, "WebSocket upgrade required")
          end

          upgrade(env)
        end

        private

        # Async::WebSocket::Adapters::Rack.open, except that it lets Connection wrap the stream.
        def upgrade(env)
          request = ::Protocol::Rack::Request[env]
          protocol = PROTOCOL if request.headers["sec-websocket-protocol"]&.include?(PROTOCOL)
          response = Async::WebSocket::Response.for(request, protocol: protocol) do |stream|
            socket = Connection.new(stream, protocol, max_message_bytes: @config.max_message_bytes)
            serve(socket, env)
          ensure
            socket&.close
            stream.close
          end
          ::Protocol::Rack::Adapter.make_response(env, response)
        end

        def serve(socket, env)
          return socket.close(4406, "Subprotocol not acceptable") unless socket.protocol

          Session.new(socket, Rack::Request.new(env), @config).run
        end

        # Middleware such as Rails' may modify the response, so it must not be shared.
        def text_response(status, body) = [status, { "content-type" => "text/plain" }, [body]]

        # Browsers always send Origin with a WebSocket upgrade; clients without it are not browsers,
        # so cross-site WebSocket hijacking does not apply to them.
        def origin_allowed?(origin)
          origin.nil? || @config.allowed_origins == :any || @config.allowed_origins.include?(origin)
        end
      end
    end
  end
end

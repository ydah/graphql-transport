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
        :on_revalidate, :persisted_documents, :persisted_documents_only
      ) do
        def initialize(
          schema:, allowed_origins:, on_connect: ->(_payload, _request) { {} }, connection_init_timeout: 3,
          keepalive: 25, pong_timeout: 10, max_operations_per_connection: 100, max_message_bytes: 64 * 1024,
          max_outbox: 1000, allowed_operations: Execution::OPERATION_TYPES, revalidate_every: nil, on_revalidate: nil,
          persisted_documents: nil, persisted_documents_only: false
        )
          PersistedDocuments.verify!(persisted_documents, persisted_documents_only)
          raise ArgumentError, "revalidate_every needs on_revalidate" if revalidate_every && !on_revalidate

          super
        end
      end

      # Rack endpoint: checks the Origin, upgrades to graphql-transport-ws and runs a Session.
      class App
        include Endpoint

        NEEDS_FALCON = "GraphQL::Transport::WebSocket::App needs Falcon, and another server runs this application. " \
                       "In Rails, start it with: bin/rails server -u falcon"

        def initialize(**)
          @config = Config.new(**)
          @shutdown = Shutdown.new
        end

        def call(env)
          return text_response(403, "Forbidden") unless origin_allowed?(env["HTTP_ORIGIN"])

          unless Async::WebSocket::Adapters::Rack.websocket?(env)
            return text_response(426, "WebSocket upgrade required")
          end

          raise GraphQL::Error, NEEDS_FALCON unless Async::Task.current?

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

          session = Session.new(socket, Rack::Request.new(env), @config)
          @shutdown.add(session)
          session.run
        ensure
          @shutdown.delete(session)
        end
      end
    end
  end
end

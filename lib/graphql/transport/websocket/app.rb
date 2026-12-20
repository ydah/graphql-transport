# frozen_string_literal: true

require "rack"
require "async/websocket/adapters/rack"

module GraphQL
  module Transport
    module WebSocket
      PROTOCOL = "graphql-transport-ws"

      Config = Data.define(
        :schema, :allowed_origins, :on_connect, :connection_init_timeout, :keepalive, :pong_timeout,
        :max_operations_per_connection, :max_message_bytes, :max_outbox, :allowed_operations
      ) do
        def initialize(
          schema:, allowed_origins:, on_connect: ->(_payload, _request) { {} }, connection_init_timeout: 3,
          keepalive: 25, pong_timeout: 10, max_operations_per_connection: 100, max_message_bytes: 64 * 1024,
          max_outbox: 1000, allowed_operations: %i[query mutation subscription]
        )
          super
        end
      end

      # Rack endpoint: checks the Origin, upgrades to graphql-transport-ws and runs a Session.
      class App
        FORBIDDEN = [403, { "content-type" => "text/plain" }, ["Forbidden"]].freeze
        UPGRADE_REQUIRED = [426, { "content-type" => "text/plain" }, ["WebSocket upgrade required"]].freeze

        def initialize(**)
          @config = Config.new(**)
        end

        def call(env)
          return FORBIDDEN unless origin_allowed?(env["HTTP_ORIGIN"])

          response = Async::WebSocket::Adapters::Rack.open(env, protocols: [PROTOCOL]) do |socket|
            if socket.protocol == PROTOCOL
              Session.new(socket, Rack::Request.new(env), @config).run
            else
              socket.close(4406, "Subprotocol not acceptable")
            end
          end
          response || UPGRADE_REQUIRED
        end

        private

        # Browsers always send Origin with a WebSocket upgrade; clients without it are not browsers,
        # so cross-site WebSocket hijacking does not apply to them.
        def origin_allowed?(origin)
          origin.nil? || @config.allowed_origins == :any || @config.allowed_origins.include?(origin)
        end
      end
    end
  end
end

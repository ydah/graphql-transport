# frozen_string_literal: true

require "json"
require "protocol/websocket"

module GraphQL
  module Transport
    module WebSocket
      # Parses one client frame into a Hash, or raises Invalid (the session closes with 4400).
      module Message
        class Invalid < StandardError; end

        VALIDATORS = {
          "connection_init" => ->(message) { payload?(message) },
          "ping" => ->(message) { payload?(message) },
          "pong" => ->(message) { payload?(message) },
          "subscribe" => lambda do |message|
            payload = message["payload"]
            id?(message) && payload.is_a?(Hash) && payload["query"].is_a?(String) &&
              (payload["variables"].nil? || payload["variables"].is_a?(Hash)) &&
              (payload["operationName"].nil? || payload["operationName"].is_a?(String))
          end,
          "complete" => ->(message) { id?(message) }
        }.freeze

        def self.parse(frame, max_bytes:)
          raise Invalid, "Binary frames are not supported" unless frame.is_a?(Protocol::WebSocket::TextMessage)
          raise Invalid, "Message exceeds #{max_bytes} bytes" if frame.buffer.bytesize > max_bytes

          message = JSON.parse(frame.buffer)
          validator = VALIDATORS[message["type"]] if message.is_a?(Hash)
          raise Invalid, "Invalid message" unless validator&.call(message)

          message
        rescue JSON::ParserError
          raise Invalid, "Invalid message"
        end

        def self.id?(message) = message["id"].is_a?(String) && !message["id"].empty?
        def self.payload?(message) = message["payload"].nil? || message["payload"].is_a?(Hash)
      end
    end
  end
end

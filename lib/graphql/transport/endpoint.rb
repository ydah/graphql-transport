# frozen_string_literal: true

module GraphQL
  module Transport
    # What the Rack endpoints share. Expects allowed_origins in @config.
    module Endpoint
      private

      # Middleware such as Rails' may modify the response, so it must not be shared.
      def text_response(status, body, headers = {}) = [status, { "content-type" => "text/plain", **headers }, [body]]

      # Browsers always send Origin with a WebSocket upgrade and with a cross-origin fetch or EventSource. Requests
      # without it are same-origin or not from a browser, so cross-site request forgery does not apply to them.
      def origin_allowed?(origin)
        origin.nil? || @config.allowed_origins == :any || @config.allowed_origins.include?(origin)
      end
    end
  end
end

# frozen_string_literal: true

module GraphQL
  module Transport
    # Publishes "<name>.graphql_transport" through ActiveSupport::Notifications when it is loaded.
    module Instrumentation
      def self.instrument(name, payload = {}, &block)
        if defined?(ActiveSupport::Notifications)
          ActiveSupport::Notifications.instrument("#{name}.graphql_transport", payload, &block)
        elsif block
          yield payload
        end
      end
    end
  end
end

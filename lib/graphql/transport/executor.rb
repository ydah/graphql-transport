# frozen_string_literal: true

module GraphQL
  module Transport
    # Runs application code the way Rails runs a request: when the block ends, its database connections go back to the
    # pool and CurrentAttributes are reset. A connection's own request ends only with the connection.
    module Executor
      def self.wrap(&)
        application = ::Rails.application if defined?(::Rails.application)
        application ? application.executor.wrap(&) : yield
      end
    end
  end
end

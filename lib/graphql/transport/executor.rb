# frozen_string_literal: true

module GraphQL
  module Transport
    # Runs application code the way Rails runs a request: when the block ends, its database connections go back to the
    # pool and CurrentAttributes are reset. A connection's own request ends only with the connection.
    module Executor
      NEEDS_FIBERS = "Set `config.active_support.isolation_level = :fiber` in config/application.rb. The clients of " \
                     "a Falcon process share one thread, so with :thread they would get each other's Current.user"

      # Called for every client before any code of the application runs for it.
      def self.verify!
        return unless defined?(::Rails.application) && ::Rails.application && Async::Task.current?

        raise GraphQL::Error, NEEDS_FIBERS if ActiveSupport::IsolatedExecutionState.isolation_level != :fiber
      end

      def self.wrap(&)
        application = ::Rails.application if defined?(::Rails.application)
        application ? application.executor.wrap(&) : yield
      end
    end
  end
end

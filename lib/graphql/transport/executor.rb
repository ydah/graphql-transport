# frozen_string_literal: true

module GraphQL
  module Transport
    # Runs application code the way Rails runs a request: when the block ends, its database connections go back to the
    # pool and CurrentAttributes are reset. A connection's own request ends only with the connection.
    module Executor
      NEEDS_FIBERS = "Set `config.active_support.isolation_level = :fiber` in config/application.rb. The clients of " \
                     "a process share one thread, so with :thread they would get each other's Current.user"

      # Called for every client before any code of the application runs for it.
      def self.verify!
        return unless application && Async::Task.current?

        raise GraphQL::Error, NEEDS_FIBERS if ActiveSupport::IsolatedExecutionState.isolation_level != :fiber
      end

      # The Rails application, if there is one.
      def self.application = (::Rails.application if defined?(::Rails.application))

      # Waits for application code that runs in another task or thread. A request holds the lock with which Rails keeps
      # code from being unloaded, and that code needs the lock too, but cannot get it while another request waits to
      # unload. So this request gives the lock back meanwhile.
      def self.await
        application = self.application
        return yield unless application&.executor&.active? && application.config.reloading_enabled?

        interlock = ActiveSupport::Dependencies.interlock
        interlock.done_running
        begin
          yield
        ensure
          interlock.start_running
        end
      end

      def self.wrap(&)
        application = self.application
        application ? application.executor.wrap(&) : yield
      end
    end
  end
end

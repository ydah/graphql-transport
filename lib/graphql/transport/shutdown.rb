# frozen_string_literal: true

require "async"

module GraphQL
  module Transport
    # Calls #shut_down on the open sessions when the server stops. Falcon lets the requests in progress finish, so it
    # does not interrupt the task a session runs in, but it does interrupt a task that belongs to no request.
    class Shutdown
      def initialize
        @sessions = {}.compare_by_identity
        @idle = nil # closed to end the watcher, which would keep the reactor running
      end

      def add(session)
        return unless Async::Task.current?

        @sessions[session] = true
        start_watcher unless @idle
      end

      def delete(session)
        return unless @sessions.delete(session) && @sessions.empty?

        @idle.close
        @idle = nil
      end

      private

      # Sets @idle first, because starting a task may switch to another session's fiber.
      def start_watcher
        idle = @idle = Thread::Queue.new
        Async::Task.run(Fiber.scheduler, annotation: "graphql-transport shutdown") do
          idle.pop
        ensure
          @sessions.keys.each(&:shut_down) unless idle.closed? # rubocop:disable Style/HashEachMethods
        end
      end
    end
  end
end

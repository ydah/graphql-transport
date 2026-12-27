# frozen_string_literal: true

require "async"

module GraphQL
  module Transport
    # Calls #shut_down on the open sessions when the server stops. Falcon lets the requests in progress finish, so it
    # does not interrupt the task a session runs in, but it does interrupt a task that belongs to no request.
    # Does the same before Rails reloads the code: the sessions keep the old schema, which triggers no longer reach, and
    # a client that connects again gets the new one.
    class Shutdown
      def initialize
        @sessions = {}.compare_by_identity
        @idle = nil # closed to end the watcher, which would keep the reactor running
        @in_reactor = false # whether the sessions run in the reactor of this gem
        application = ::Rails.application if defined?(::Rails.application)
        @reloader = application&.reloader
      end

      def add(session)
        return unless Async::Task.current?

        @in_reactor = Reactor.current?
        shut_down_before_reload if @reloader
        @sessions[session] = true
        start_watcher unless @idle
      end

      def delete(session)
        return unless @sessions.delete(session) && @sessions.empty?

        @idle.close
        @idle = nil
      end

      private

      # Rails 8.2 waits for the requests in progress, those of the sessions included, before it unloads the code. Rails
      # puts the hook that waits first when it boots, so this one is added later, with the first session.
      def shut_down_before_reload
        @reloader.to_run(prepend: true, &method(:shut_down_sessions))
        @reloader = nil
      end

      # Sets @idle first, because starting a task may switch to another session's fiber.
      def start_watcher
        idle = @idle = Thread::Queue.new
        Async::Task.run(Fiber.scheduler, annotation: "graphql-transport shutdown") do
          idle.pop
        ensure
          shut_down_sessions unless idle.closed?
        end
      end

      # Rails reloads the code in the thread of a request.
      def shut_down_sessions
        return Reactor.run { shut_down_sessions } if @in_reactor && Reactor.elsewhere?

        @sessions.keys.each(&:shut_down) # rubocop:disable Style/HashEachMethods
      end
    end
  end
end

# frozen_string_literal: true

require "async"
require "console"

module GraphQL
  module Transport
    module Broker
      # A broker with a server between the processes. One task per process receives every event and reconnects with
      # backoff. Delivery is at most once: events published while its connection is down are lost.
      # Subclasses connect in #connect, wait for one event in #receive ([channel, payload], or nil for anything else),
      # and raise an error when the connection fails. A connection can die without a sign, so #receive asks the
      # server for one after HEARTBEAT seconds without an event, and fails when none comes within TIMEOUT seconds.
      class Remote < Base
        HEARTBEAT = 15
        TIMEOUT = 10
        MAX_RECONNECT_DELAY = 30
        FIRST_CONNECTION = 2 # seconds that #subscribe waits for the process's first connection
        IDLE = 1 # seconds after which #publish asks the server whether the connection still works

        def initialize
          super
          @handlers = {}
          @listener = nil
          @connecting = Thread::Queue.new # closed after the first attempt
          @publish_lock = Thread::Mutex.new
          @published_at = nil
        end

        # A client is told that it is connected after this, and should then miss nothing. A blocking fiber cannot wait
        # for the listener.
        def subscribe(channel, &handler)
          @handlers[channel] = handler
          start_listener unless @listener
          return if @connecting.closed? || !Fiber.current_scheduler

          @connecting.pop(timeout: FIRST_CONNECTION)
          @connecting.close
        end

        def unsubscribe(channel)
          @handlers.delete(channel)
        end

        def close
          @listener&.stop
          @listener = nil
          disconnect
        end

        private

        # Runs publish while no other fiber does. GraphQL::Dataloader resolves fields in blocking fibers, which cannot
        # wait for another fiber of their thread; there the block has to do without the shared connection.
        def exclusively(publish)
          begin
            @publish_lock.lock
          rescue ThreadError
            return yield
          end
          begin
            check_publisher if @published_at && now - @published_at >= IDLE
            publish.call.tap { @published_at = now }
          ensure
            @publish_lock.unlock
          end
        end

        # Servers and firewalls close connections that nobody uses. Sending an event a second time after a failure could
        # deliver it twice, so subclasses find out before they send it, and replace a connection that does not answer.
        def check_publisher = nil

        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        # Not a child of the current request's task: the listener serves every session in the process.
        def start_listener
          scheduler = Fiber.scheduler or raise GraphQL::Error, "#{self.class} must subscribe inside an Async reactor"
          @listener = Async::Task.run(scheduler, transient: true, annotation: "graphql-transport listener") { listen }
        end

        # An error here must not end the listener.
        def report(event, **payload)
          @on_reconnect&.each(&:call) if event == :reconnect
          Instrumentation.instrument("broker", { event: event, **payload })
        rescue StandardError => e
          Console.error(self, e)
        end

        def listen
          delay = 1
          lost_at = nil
          loop do
            connect
            @connecting.close
            report(:reconnect, duration: now - lost_at) if lost_at
            lost_at = nil
            delay = 1
            loop { dispatch(*receive) }
          rescue StandardError => e # also of the application, such as a proc for the password
            Console.warn(self, "Subscriber connection lost, reconnecting in #{delay}s", e)
            @connecting.close
            disconnect
            report(:disconnect, error: e) unless lost_at
            lost_at ||= now
            sleep delay
            delay = [delay * 2, MAX_RECONNECT_DELAY].min
          end
        end
      end
    end
  end
end

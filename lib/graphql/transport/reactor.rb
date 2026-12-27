# frozen_string_literal: true

require "async"
require "io/stream"

module GraphQL
  module Transport
    # One thread for the connections of a server that has no reactor, such as Puma, which gives each request a thread
    # and would soon have none left for others. Everything that touches a connection runs there, as in a Falcon process.
    module Reactor
      STOP_TIMEOUT = 5 # seconds that the process waits at its end for clients to answer the close frame

      @lock = Thread::Mutex.new
      @thread = @jobs = nil

      # A response whose connection goes on in the reactor once the server has written the headers.
      class Handover
        def initialize(body)
          @body = body
          @taken = false
        end

        def call(socket)
          @taken = true
          Reactor.run do
            @body.call(IO::Stream(socket))
          rescue IOError, SystemCallError
            nil # the client has gone
          end
        end

        # The server found that the client had gone before it wrote the headers.
        def close
          Reactor.run { @body.close } if !@taken && @body.respond_to?(:close)
        end
      end

      class << self
        # Whether there is one in this process and the caller is not in it.
        def elsewhere? = @thread&.alive? && !current?
        def current? = Thread.current.equal?(@thread)

        # Runs the block in a task of its own.
        def run(&job)
          @lock.synchronize { start unless @thread&.alive? }
          @jobs.push(job)
        end

        # Returns what the block returns, or raises its error.
        def call
          answer = Thread::Queue.new
          run do
            answer.push([yield, nil])
          rescue StandardError => e
            answer.push([nil, e])
          ensure
            answer.close
          end
          result, error = Executor.await { answer.pop }
          raise error if error

          result
        end

        private

        # The process may be the child of one that had a reactor, whose thread it did not inherit.
        def start
          jobs = @jobs = Thread::Queue.new
          thread = @thread = Thread.new do
            Sync do
              while (job = jobs.pop)
                Async::Task.run(Fiber.scheduler, &job)
              end
              Connections.close(Stats.sessions, :shut_down)
            end
          end
          thread.name = "graphql-transport"
          at_exit do
            jobs.close
            thread.join(STOP_TIMEOUT)
          end
        end
      end
    end
  end
end

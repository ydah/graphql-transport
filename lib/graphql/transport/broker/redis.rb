# frozen_string_literal: true

require "async"
require "console"
require "redis-client"

module GraphQL
  module Transport
    module Broker
      # Redis Pub/Sub. Delivery is at most once: events published while the subscriber
      # connection is down are lost.
      class Redis < Base
        MAX_RECONNECT_DELAY = 30

        def initialize(url: nil, **)
          super()
          @config = RedisClient.config(url: url, **)
          @publisher = @config.new_client
          @publish_lock = Thread::Mutex.new
          @send_lock = Thread::Mutex.new
          @handlers = {}
          @pubsub = nil
          @listener = nil
        end

        # redis-client connections must not be shared by concurrent fibers.
        def publish(channel, payload)
          @publish_lock.synchronize { @publisher.call("PUBLISH", channel, payload) }
        end

        def subscribe(channel, &handler)
          @handlers[channel] = handler
          @listener ||= start_listener
          send_command("SUBSCRIBE", channel)
        end

        def unsubscribe(channel)
          @handlers.delete(channel)
          send_command("UNSUBSCRIBE", channel)
        end

        def close
          @listener&.stop
          @listener = nil
          @pubsub&.close
          @publish_lock.synchronize { @publisher.close }
        end

        private

        # Not a child of the current request's task: the listener serves every session in the process.
        def start_listener
          scheduler = Fiber.scheduler or raise GraphQL::Error,
                                               "Broker::Redis#subscribe must run inside an Async reactor"
          Async::Task.run(scheduler, transient: true, annotation: "graphql-transport redis listener") { listen }
        end

        # A failed write means the connection is down; the listener subscribes every channel again on reconnect.
        def send_command(*command)
          @send_lock.synchronize { @pubsub&.call(*command) }
        rescue RedisClient::Error
          nil
        end

        def listen
          delay = 1
          reconnecting = false
          loop do
            @pubsub = @config.new_client.pubsub
            @send_lock.synchronize { @pubsub.call("SUBSCRIBE", *@handlers.keys) } unless @handlers.empty?
            Instrumentation.instrument("broker", { event: :reconnect }) if reconnecting
            delay = 1
            receive_events
          rescue RedisClient::Error => e
            Console.warn(self, "Redis subscriber connection lost, reconnecting in #{delay}s", e)
            @pubsub&.close
            @pubsub = nil
            reconnecting = true
            sleep delay
            delay = [delay * 2, MAX_RECONNECT_DELAY].min
          end
        end

        def receive_events
          loop do
            type, channel, payload = @pubsub.next_event
            next unless type == "message"

            begin
              @handlers[channel]&.call(payload)
            rescue StandardError => e
              Console.error(self, "Handler for #{channel} failed", e)
            end
          end
        end
      end
    end
  end
end

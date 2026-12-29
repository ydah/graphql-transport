# frozen_string_literal: true

require "redis-client"
require_relative "remote"

module GraphQL
  module Transport
    module Broker
      # Redis Pub/Sub, with one Redis channel per topic.
      class Redis < Remote
        # In a blocking fiber of a thread with a scheduler, Socket.tcp of Ruby 3.4 can wait forever for a pipe to close.
        module ConnectInThread
          def connect(_config)
            Thread.new do
              Thread.current.report_on_exception = false # as #value raises it
              super
            end.value
          end
        end
        private_constant :ConnectInThread

        def initialize(url: nil, middlewares: nil, **)
          super()
          @config = RedisClient.config(url: url, middlewares: [ConnectInThread, *middlewares], **)
          @publisher = @config.new_client
          @send_lock = Thread::Mutex.new
          @pubsub = nil
        end

        # redis-client connections must not be shared by concurrent fibers.
        def publish(channel, payload)
          exclusively(-> { @publisher.call("PUBLISH", channel, payload) }) do
            client = @config.new_client
            client.call("PUBLISH", channel, payload)
          ensure
            client&.close
          end
        end

        def subscribe(channel, &)
          super
          send_command("SUBSCRIBE", channel) if @handlers.key?(channel) # or the client left meanwhile
        end

        def unsubscribe(channel)
          super
          send_command("UNSUBSCRIBE", channel)
        end

        def close
          super
          @publish_lock.synchronize { @publisher.close }
        end

        private

        # The client connects again by itself for the next command.
        def check_publisher
          @publisher.call("PING")
        rescue RedisClient::Error
          nil
        end

        def connect
          @pubsub = @config.new_client.pubsub
          return if @handlers.empty?

          @send_lock.synchronize { @pubsub.call("SUBSCRIBE", *@handlers.keys) }
          @pubsub.next_event(TIMEOUT) # the answer, after which nothing is missed
        end

        def disconnect
          @pubsub&.close
          @pubsub = nil
        end

        # A failed write means the connection is down; #connect subscribes every channel again.
        def send_command(*command)
          @send_lock.synchronize { @pubsub&.call(*command) }
        rescue RedisClient::Error
          nil
        end

        def receive
          type, channel, payload = @pubsub.next_event(HEARTBEAT) || ping
          [channel, payload] if type == "message"
        end

        # Returns the next event, which is the answer unless a message came first.
        def ping
          send_command("PING")
          @pubsub.next_event(TIMEOUT) or raise RedisClient::ReadTimeoutError, "no answer to PING"
        end
      end
    end
  end
end

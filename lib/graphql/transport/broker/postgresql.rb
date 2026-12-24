# frozen_string_literal: true

require "pg"
require_relative "remote"

module GraphQL
  module Transport
    module Broker
      # PostgreSQL LISTEN / NOTIFY. Every topic shares one channel, because channel names are limited to 63 bytes, so
      # each process receives every event and drops those without a subscriber.
      class PostgreSQL < Remote
        class PayloadTooLarge < GraphQL::Error; end

        CHANNEL = "graphql_transport"
        MAX_BYTES = 7999 # NOTIFY refuses 8000

        # Takes a connection URL, the options of PG.connect, or both.
        def initialize(url: nil, **options)
          super()
          options = { connect_timeout: TIMEOUT, **options } unless url.to_s.include?("connect_timeout=")
          @arguments = [*url, { client_encoding: "UTF8", **options }]
          @publisher = @subscriber = nil
        end

        def publish(channel, payload)
          message = "#{channel.bytesize}:#{channel}#{payload}"
          if message.bytesize > MAX_BYTES
            raise PayloadTooLarge, "the event takes #{message.bytesize} bytes, but NOTIFY takes at most #{MAX_BYTES}"
          end

          exclusively(-> { notify(message) }) do
            connection = PG.connect(*@arguments)
            send_notify(connection, message)
          ensure
            connection&.close
          end
        end

        def close
          super
          @publish_lock.synchronize { close_publisher }
        end

        private

        def errors = [PG::Error]

        def check_publisher
          query(@publisher, "SELECT 1") if @publisher && @publisher_pid == Process.pid
        rescue PG::Error
          close_publisher
        end

        def connect
          @subscriber = PG.connect(*@arguments)
          listen_to_channel
        end

        def listen_to_channel = query(@subscriber, "LISTEN #{CHANNEL}")

        def disconnect
          @subscriber&.close
          @subscriber = nil
        end

        def receive
          message = nil
          @subscriber.wait_for_notify(HEARTBEAT) { |_channel, _pid, extra| message = extra } || listen_to_channel
          size, rest = message.to_s.split(":", 2)
          return unless rest # someone else's NOTIFY on this channel

          [rest.byteslice(0, size.to_i), rest.byteslice(size.to_i..)]
        end

        # Not retried, since the event may have been sent; the next one gets a new connection.
        def notify(message)
          discard_publisher if @publisher && @publisher_pid != Process.pid
          @publisher_pid = Process.pid
          @publisher ||= PG.connect(*@arguments)
          sent = send_notify(@publisher, message)
        ensure
          close_publisher unless sent
        end

        def send_notify(connection, message)
          query(connection, "SELECT pg_notify($1, $2)", [CHANNEL, message])
        end

        # Like exec_params, which would wait for an answer without a limit.
        def query(connection, sql, parameters = [])
          connection.send_query_params(sql, parameters)
          connection.block(TIMEOUT) or raise PG::ConnectionBad, "no answer within #{TIMEOUT} seconds"
          connection.get_last_result
        end

        # After a fork the socket still belongs to the parent, and finishing the connection would end the parent's.
        def discard_publisher
          @publisher.socket_io.reopen(IO::NULL)
          @publisher = nil
        end

        def close_publisher
          @publisher&.close
          @publisher = nil
        end
      end
    end
  end
end

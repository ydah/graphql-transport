# frozen_string_literal: true

require "json"

module GraphQL
  module Transport
    module WebSocket
      # The only writer of a socket. Messages from any fiber go through the queue,
      # so frames written by concurrent operations never interleave.
      class Outbox
        DISCONNECTED = [Protocol::WebSocket::ClosedError, EOFError, IOError, Errno::ECONNRESET, Errno::EPIPE].freeze

        def initialize(socket, max:)
          @socket = socket
          @max = max
          @queue = Thread::Queue.new
          @close_frame = nil
        end

        def full? = @queue.size >= @max

        def push(message)
          @queue << message unless @queue.closed?
        end

        # Drops queued messages: the connection is ending, and a slow reader must not delay the close frame.
        def close(code, reason)
          return if @queue.closed?

          @close_frame = [code, reason]
          @queue.clear
          @queue.close
        end

        def run
          while (message = @queue.pop)
            @socket.write(JSON.generate(message))
            @socket.flush
          end
          @socket.close(*@close_frame)
        rescue *DISCONNECTED
          nil
        end
      end
    end
  end
end

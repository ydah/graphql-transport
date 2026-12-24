# frozen_string_literal: true

module GraphQL
  module Transport
    module WebSocket
      # The only writer of a socket. Messages (JSON strings) from any fiber go through the queue,
      # so frames written by concurrent operations never interleave.
      class Outbox
        BATCH_BYTES = 16 * 1024 # queued messages go to the network together up to this size
        DISCONNECTED = [::Protocol::WebSocket::ProtocolError, ::Protocol::HTTP::Error, IOError, SystemCallError].freeze

        def initialize(socket, max:)
          @socket = socket
          @max = max
          @queue = Thread::Queue.new
          @close_frame = nil
        end

        def size = @queue.size
        def full? = size >= @max

        def push(message)
          @queue << message unless @queue.closed?
        end

        # Drops queued messages: the connection is ending, and a slow reader must not delay the close frame.
        # The stream stays open so the session can read the client's close frame; closing it with unread
        # input makes the kernel send RST, and the client would lose the close code.
        def close(code, reason)
          return if @queue.closed?

          @close_frame = [code, reason]
          @queue.clear
          @queue.close
        end

        # The block runs before every wait and returns the seconds until it wants to run again, or nil. This saves
        # the session a task for its timers. A write that takes longer than write_timeout raises Async::TimeoutError.
        def run(write_timeout: nil)
          @write_timeout = write_timeout
          until @queue.empty? && @queue.closed?
            message = @queue.pop(timeout: yield) or next
            write(message, batch: true)
          end
          @socket.send_close(*@close_frame)
        rescue *DISCONNECTED
          nil
        end

        # Sends the message ahead of the queued ones. Only the block of #run may call this.
        def write(message, batch: false)
          return write_frames(message, batch) unless @write_timeout

          Async::Task.current.with_timeout(@write_timeout) { write_frames(message, batch) }
        end

        private

        def write_frames(message, batch)
          size = 0
          while message
            @socket.write(message)
            size += message.bytesize
            message = (@queue.pop if batch && size < BATCH_BYTES && !@queue.empty?)
          end
          @socket.flush
          @socket.drain
        end
      end
    end
  end
end

# frozen_string_literal: true

require "async/websocket/connection"

module GraphQL
  module Transport
    module WebSocket
      # The server side of one WebSocket. Bounds what the server buffers for a client in both directions.
      # Extensions are not negotiated: permessage-deflate keeps about 150 KB of zlib state per connection, and a small
      # compressed message can inflate far beyond max_message_bytes.
      class Connection < Async::WebSocket::Connection
        # Raises the size check to the stream, the only place that sees a payload's length before reading it.
        # Holds what is written until the flush: a frame comes in two parts, and each would be a write to the network.
        class BoundedStream
          CONTROL_FRAME_BYTES = 125 # the protocol's own limit; frame headers are smaller
          DISCARD_BYTES = 16 * 1024

          attr_accessor :limit

          def initialize(stream)
            @stream = stream
            @limit = 0
            @pending = String.new(encoding: Encoding::BINARY)
          end

          def read(size)
            if size <= CONTROL_FRAME_BYTES || size <= @limit
              data = receive(size)
              return (data if data&.bytesize == size) # the framer would take a cut header for a whole one
            end

            discard(size)
            throw :oversized
          end

          def write(data) = @pending << data.b

          def flush
            unless @pending.empty?
              data = @pending
              @pending = String.new(encoding: Encoding::BINARY)
              @stream.write(data)
            end
            @stream.flush
          end

          def close = @stream.close

          # Falcon may put a queue without a limit between this stream and the network, which would defeat max_outbox.
          # ponytail: polls, because that queue does not tell when it was read; only slow clients get to the sleep.
          def drain
            output = @stream.output if @stream.respond_to?(:output)
            return unless output.respond_to?(:ready?)

            Async::Task.current.yield
            sleep 0.01 while output.ready? && !output.closed?
          end

          private

          # protocol-http1 drops its stream when it closes the connection, as after a failed write, and still reads on.
          def receive(size)
            @stream.read(size)
          rescue NoMethodError => e
            raise unless e.name == :readpartial && e.receiver.nil?

            raise EOFError, "The connection is closed"
          end

          # Reads the payload away, so the frames after it, such as the client's close frame, are still understood.
          def discard(size)
            while size.positive? && (chunk = receive([size, DISCARD_BYTES].min))
              size -= chunk.bytesize
            end
          end
        end

        def initialize(stream, protocol, max_message_bytes:)
          @stream = BoundedStream.new(stream)
          @max_message_bytes = max_message_bytes
          super(::Protocol::WebSocket::Framer.new(@stream), protocol)
        end

        def read
          @stream.limit = @max_message_bytes
          catch(:oversized) { return super }
          @frames.clear
          raise Message::Invalid, "Message exceeds #{@max_message_bytes} bytes"
        end

        # An empty fragment counts as a byte, or a client could send them forever.
        def read_frame
          frame = super or return
          if frame.opcode < ::Protocol::WebSocket::CloseFrame::OPCODE
            @stream.limit -= [frame.length, 1].max
            throw :oversized if @stream.limit.negative?
          end
          frame
        end

        # Nobody flushes after a pong or a close frame.
        def write_frame(frame)
          super.tap { flush if frame.control? }
        end

        # Waits until the network took everything written so far.
        def drain = @stream.drain
      end
    end
  end
end

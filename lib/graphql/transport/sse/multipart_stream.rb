# frozen_string_literal: true

module GraphQL
  module Transport
    module SSE
      # The same events in the multipart subscription protocol, which Apollo's clients speak without another package.
      # A client takes a part once it sees the boundary behind it, so each part ends with the boundary of the next.
      class MultipartStream < Stream
        ACCEPT = %r{multipart/mixed[^,]*;\s*subscriptionSpec="?1\.0}i
        CONTENT_TYPE = 'multipart/mixed;boundary="graphql";subscriptionSpec=1.0'
        BOUNDARY = "\r\n--graphql"
        PART = "\r\ncontent-type: application/json\r\n\r\n"
        KEEPALIVE = "#{PART}{}#{BOUNDARY}".freeze
        COMPLETE = "--\r\n"

        def deliver(_operation_id, payload) = push(%(#{PART}{"payload":#{payload}}#{BOUNDARY}))

        def read
          event = super
          return event if @started || event.nil?

          @started = true
          BOUNDARY + event
        end
      end
    end
  end
end

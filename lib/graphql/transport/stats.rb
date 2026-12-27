# frozen_string_literal: true

module GraphQL
  module Transport
    # What this process is serving at the moment. Readable from any thread: every read works on a copy.
    module Stats
      @sessions = {}.compare_by_identity
      @subscriptions = ObjectSpace::WeakMap.new # so that a schema class Rails has reloaded can be collected

      class << self
        # A session answers operation_count and outbox_size.
        def add(session) = @sessions[session] = true
        def delete(session) = @sessions.delete(session)
        def sessions = @sessions.keys
        def track(subscriptions) = @subscriptions[subscriptions] = true

        def to_h
          sessions = self.sessions
          { connections: sessions.size, operations: sessions.sum(&:operation_count),
            topics: @subscriptions.keys.sum(&:topic_count), max_outbox_size: sessions.map(&:outbox_size).max || 0 }
        end
      end
    end

    # Counts for this process: open connections (WebSockets and SSE responses), the operations running on them, the
    # topics with a subscriber, and the messages waiting on the connection where most are waiting.
    def self.stats = Stats.to_h
  end
end

# frozen_string_literal: true

module GraphQL
  module Transport
    # The open connections by the key that the application gave them, so that it can close them from any process.
    # A session answers revoke.
    class Connections
      CHANNEL_PREFIX = "graphql-transport:connection:"

      # Before the caller checks whether the session is still open, because this may switch fibers.
      def self.register(config, session, context)
        return unless config.connection_key

        key = Executor.wrap { config.connection_key.call(context) }
        config.schema.subscriptions.connections.add(session, key) unless key.nil?
      end

      def self.forget(config, session)
        config.schema.subscriptions.connections.delete(session) if config.connection_key
      end

      def initialize(broker)
        @broker = broker
        @sessions = {} # key => { session => true }
        @keys = {}.compare_by_identity # session => { key => true }
      end

      # A session may have several keys. It is in the table before the broker subscribes, because a broker may switch
      # fibers there, and the session may end meanwhile.
      def add(session, key)
        key = key.to_s
        new_key = !@sessions.key?(key)
        (@sessions[key] ||= {}.compare_by_identity)[session] = true
        (@keys[session] ||= {})[key] = true
        @broker.subscribe(CHANNEL_PREFIX + key) { revoke(key) } if new_key
      end

      def delete(session)
        @keys.delete(session)&.each_key do |key|
          sessions = @sessions[key]
          sessions.delete(session)
          next if sessions.any?

          @sessions.delete(key)
          @broker.unsubscribe(CHANNEL_PREFIX + key)
        end
      end

      def disconnect(key) = @broker.publish(CHANNEL_PREFIX + key.to_s, "")

      private

      def revoke(key) = @sessions[key]&.dup&.each_key(&:revoke)
    end
  end
end

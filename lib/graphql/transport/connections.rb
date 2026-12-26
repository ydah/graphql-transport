# frozen_string_literal: true

module GraphQL
  module Transport
    # The open connections by the key that the application gave them, so that it can close them from any process.
    # A session answers revoke and closed?.
    class Connections
      # Before the caller checks whether the session is still open, because this may switch fibers.
      def self.register(config, session, context)
        return unless config.connection_key

        key = Executor.wrap { config.connection_key.call(context) }
        config.schema.subscriptions.connections.add(session, key) unless key.nil? || session.closed?
      end

      def self.forget(config, session)
        config.schema.subscriptions.connections.delete(session) if config.connection_key
      end

      # Closing calls the application, whose error must not keep the other connections open.
      def self.close(sessions, method)
        sessions.each do |session|
          session.public_send(method)
        rescue StandardError => e
          Console.error(self, "Closing a connection failed", e)
        end
      end

      # The same in every process, which an object's "#<User:0x...>" is not.
      def self.key(value)
        text = value.to_s
        return Broker.utf8(text) unless value.nil? || text.start_with?("#<")

        raise ArgumentError, "the key of a connection must be an id or another text, got #{value.class}"
      end

      def initialize(broker, schema)
        @broker = broker
        @channel_prefix = "graphql-transport:connection:#{schema}:"
        @sessions = {} # key => { session => true }
        @keys = {}.compare_by_identity # session => { key => true }
      end

      # A session may have several keys. It is in the table before the broker subscribes, because a broker may switch
      # fibers there, and the session may end meanwhile.
      def add(session, key)
        key = self.class.key(key)
        new_key = !@sessions.key?(key)
        (@sessions[key] ||= {}.compare_by_identity)[session] = true
        (@keys[session] ||= {})[key] = true
        @broker.subscribe(@channel_prefix + key) { revoke(key) } if new_key
      end

      def delete(session)
        @keys.delete(session)&.each_key do |key|
          sessions = @sessions[key]
          sessions.delete(session)
          next if sessions.any?

          @sessions.delete(key)
          @broker.unsubscribe(@channel_prefix + key)
        end
      end

      def disconnect(key) = @broker.publish(@channel_prefix + key, "")

      def sessions = @keys.keys

      private

      def revoke(key) = self.class.close(@sessions.fetch(key, {}).keys, :revoke)
    end
  end
end

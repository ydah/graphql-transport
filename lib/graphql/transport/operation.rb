# frozen_string_literal: true

module GraphQL
  module Transport
    # An operation on a connection that carries several, and the session Subscriptions delivers its events to.
    # The connection compares the operation itself, because the client may have used its id again.
    Operation = Struct.new(:connection, :id, :task, :context, :subscription_id) do
      def bind_subscription(_operation_id, subscription_id)
        self.subscription_id = subscription_id if connection.running?(self)
      end

      def unbind_subscription(_operation_id, _subscription_id) = connection.finish(self)
      def deliver(_operation_id, payload) = connection.deliver(id, payload)
      def interrupt = connection.interrupt
    end
  end
end

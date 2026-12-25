# frozen_string_literal: true

require "json"
require "graphql/transport"

module GraphQL
  module Transport
    # Test support; not loaded by graphql-transport itself.
    module Testing
      # Stands in for the connection of a client that subscribed.
      class Subscription
        # What the client received, as parsed JSON. The first is the answer to the subscription itself, unless its
        # subscribe method returns :no_response, as it does by default.
        attr_reader :results

        def initialize
          @results = []
          @id = nil
        end

        # Whether the server ended the subscription, or never started it because of an error.
        def completed? = @id.nil?

        def bind_subscription(_operation_id, subscription_id) = @id = subscription_id
        def unbind_subscription(_operation_id, _subscription_id) = @id = nil
        def deliver(_operation_id, payload) = @results << JSON.parse(payload)
        def end_on(schema) = @id && schema.subscriptions.delete_subscription(@id)
      end

      # Subscribes without a server, yields the Subscription, and unsubscribes after the block. Returns what the block
      # returns. The schema has to use Broker::Memory, which delivers an event before trigger returns.
      def self.subscribe(schema, query, variables: {}, operation_name: nil, context: {})
        verify!(schema)
        subscription = Subscription.new
        response = schema.execute(
          query, variables: JSON.parse(JSON.generate(variables)), operation_name: operation_name,
                 context: context.merge(transport: { session: subscription, operation_id: nil })
        ).to_h
        waiting = !subscription.completed? && response == { "data" => {} }
        subscription.deliver(nil, JSON.generate(response)) unless waiting
        yield subscription
      ensure
        subscription&.end_on(schema)
      end

      def self.verify!(schema)
        unless schema.subscriptions.is_a?(Subscriptions)
          raise ArgumentError, "#{schema} needs `use GraphQL::Transport::Subscriptions` to run subscriptions"
        end
        return if schema.subscriptions.broker.is_a?(Broker::Memory)

        raise ArgumentError, "#{schema} needs `broker: GraphQL::Transport::Broker::Memory.new` in the test " \
                             "environment, got #{schema.subscriptions.broker.class}"
      end
      private_class_method :verify!
    end
  end
end

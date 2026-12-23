# frozen_string_literal: true

require "console"

module GraphQL
  module Transport
    # Keeps subscriptions in process memory, like GraphQL::Subscriptions::ActionCableSubscriptions,
    # and relays triggers through a broker so every process re-runs the queries of its own sessions.
    # The tables are touched only from fibers of one thread, so they need no lock.
    class Subscriptions < GraphQL::Subscriptions
      CHANNEL_PREFIX = "graphql-transport:event:"

      def initialize(broker: Broker::Memory.new, **rest)
        super(**rest)
        @broker = broker
        @queries = {} # subscription id => GraphQL::Query
        @events = {} # topic => { fingerprint => [GraphQL::Subscriptions::Event] }
      end

      def write_subscription(query, events)
        transport = query.context[:transport] or
          raise GraphQL::Error, "GraphQL::Transport::Subscriptions needs context[:transport] from a transport session"
        subscription_id = query.context[:subscription_id] ||= build_id
        @queries[subscription_id] = query
        transport[:session].bind_subscription(transport[:operation_id], subscription_id)
        events.each { |event| add_event(event) }
      end

      def execute_all(event, object)
        @broker.publish(CHANNEL_PREFIX + event.topic, GraphQL::Subscriptions::Serialize.dump(object))
      end

      def deliver(subscription_id, result)
        query = @queries[subscription_id] or return
        transport = query.context[:transport]
        transport[:session].push(id: transport[:operation_id], type: "next", payload: result.to_h)
      end

      def read_subscription(subscription_id)
        query = @queries[subscription_id] or return
        {
          query_string: query.query_string,
          variables: query.provided_variables,
          context: query.context.to_h,
          operation_name: query.operation_name
        }
      end

      def delete_subscription(subscription_id)
        query = @queries.delete(subscription_id) or return
        transport = query.context[:transport]
        transport[:session].unbind_subscription(transport[:operation_id], subscription_id)
        query.context.namespace(:subscriptions)[:events].each { |event| remove_event(event) }
      end

      private

      # The event is in the table before the broker subscribes: a broker may switch fibers there, and the
      # subscription may be deleted meanwhile.
      def add_event(event)
        topic = event.topic
        new_topic = !@events.key?(topic)
        ((@events[topic] ||= {})[event.fingerprint] ||= []) << event
        @broker.subscribe(CHANNEL_PREFIX + topic) { |payload| handle_event(topic, payload) } if new_topic
      end

      def remove_event(event)
        by_fingerprint = @events[event.topic] or return
        events = by_fingerprint[event.fingerprint]
        events&.delete(event)
        by_fingerprint.delete(event.fingerprint) if events && events.empty?
        return unless by_fingerprint.empty?

        @events.delete(event.topic)
        @broker.unsubscribe(CHANNEL_PREFIX + event.topic)
      end

      def handle_event(topic, payload)
        by_fingerprint = @events[topic] or return
        object = GraphQL::Subscriptions::Serialize.load(payload)
        Instrumentation.instrument("deliver", { topic: topic }) do |event|
          event[:count] = by_fingerprint.values.sum { |events| deliver_once(events.dup, object) }
        end
      end

      # Subscribers that share a fingerprint (broadcast: true) share one execution.
      def deliver_once(events, object)
        first = events.first
        result = execute_update(first.context[:subscription_id], first, object) or return 0
        events.each { |event| deliver(event.context[:subscription_id], result) }
        if result.context.namespace(:subscriptions)[:final_update]
          events.each { |event| delete_subscription(event.context[:subscription_id]) }
        end
        events.size
      rescue StandardError => e
        Console.error(self, "Failed to deliver #{first&.topic}", e)
        0
      end
    end
  end
end

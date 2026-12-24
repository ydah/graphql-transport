# frozen_string_literal: true

require "console"
require "json"

module GraphQL
  module Transport
    # Keeps subscriptions in process memory, like GraphQL::Subscriptions::ActionCableSubscriptions,
    # and relays triggers through a broker so every process re-runs the queries of its own sessions.
    # A transport puts transport: { session:, operation_id: } in the operation's context; its session answers
    # bind_subscription, unbind_subscription and deliver. bind_subscription returns nil or false when the operation is
    # over, since nothing would delete its subscription then.
    # The tables are touched only from fibers of one thread, so they need no lock.
    class Subscriptions < GraphQL::Subscriptions
      CHANNEL_PREFIX = "graphql-transport:event:"
      # Seconds that the subscribers of an event, each with a result of its own, may take before everything else in the
      # process gets a turn, including the tasks that send the results.
      TIME_SLICE = 0.005
      OPAQUE = "it has neither a GlobalID nor a JSON form. For Active Record objects in a Rails app without " \
               "Active Job, require \"global_id/railtie\" in config/application.rb"

      def initialize(broker: Broker::Memory.new, **rest)
        super(**rest)
        @broker = broker
        @queries = {} # subscription id => GraphQL::Query
        @events = {} # topic => { fingerprint => { event => true } }, so that removing one takes constant time
        Stats.track(self)
      end

      def topic_count = @events.size

      def write_subscription(query, events)
        transport = query.context[:transport] or
          raise GraphQL::Error, "GraphQL::Transport::Subscriptions needs context[:transport] from a transport session"
        subscription_id = query.context[:subscription_id] ||= build_id
        return unless transport[:session].bind_subscription(transport[:operation_id], subscription_id)

        @queries[subscription_id] = query
        events.each { |event| add_event(event) }
      end

      def execute_all(event, object)
        payload = GraphQL::Subscriptions::Serialize.dump(object)
        opaque = payload.include?('"#<') && find_opaque(object)
        raise GraphQL::Error, "cannot send #{opaque.class} to subscribers: #{OPAQUE}" if opaque

        @broker.publish(CHANNEL_PREFIX + event.topic, payload)
      end

      def deliver(subscription_id, result) = deliver_json(subscription_id, JSON.generate(result.to_h))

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

      # An object that Serialize does not know turns into the text "#<Post:0x...>" without an error.
      def find_opaque(object)
        children = object.is_a?(Hash) ? object.values : Array.try_convert(object) # converts a relation too
        return children.lazy.filter_map { |child| find_opaque(child) }.first if children

        object if !object.is_a?(String) && GraphQL::Subscriptions::Serialize.dump(object).start_with?('"#<')
      end

      def deliver_json(subscription_id, payload)
        query = @queries[subscription_id] or return
        transport = query.context[:transport]
        transport[:session].deliver(transport[:operation_id], payload)
      end

      # The event is in the table before the broker subscribes: a broker may switch fibers there, and the
      # subscription may be deleted meanwhile.
      def add_event(event)
        topic = event.topic
        new_topic = !@events.key?(topic)
        ((@events[topic] ||= {})[event.fingerprint] ||= {}.compare_by_identity)[event] = true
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
          resumed_at = now
          event[:count] = by_fingerprint.values.sum do |events|
            resumed_at = let_others_run if now - resumed_at > TIME_SLICE
            Executor.wrap { deliver_once(events.keys, object) }
          end
        end
      end

      # The broker waits meanwhile, so events stay in order. A result needs several turns to reach the network: one for
      # the session's writer, and one for the task in Falcon that writes to the socket.
      def let_others_run
        3.times { Async::Task.current?&.yield }
        now
      end

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # Subscribers that share a fingerprint (broadcast: true) share one execution and its JSON.
      def deliver_once(events, object)
        events.each_with_index do |event, index|
          id = event.context[:subscription_id]
          result = execute_update(id, event, object)
          return deliver_result(events.drop(index), result) if result
          return 0 if @queries.key?(id) # there is no update

          # The update ended this one subscription, and has to run for the next one too.
        end
        0
      rescue StandardError => e
        Console.error(self, "Failed to deliver #{events.first.topic}", e)
        0
      end

      def deliver_result(events, result)
        payload = JSON.generate(result.to_h)
        events.each { |event| deliver_json(event.context[:subscription_id], payload) }
        if result.context.namespace(:subscriptions)[:final_update]
          events.each { |event| delete_subscription(event.context[:subscription_id]) }
        end
        events.size
      end
    end
  end
end

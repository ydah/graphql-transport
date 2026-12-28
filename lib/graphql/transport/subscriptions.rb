# frozen_string_literal: true

require "async"
require "async/barrier"
require "async/semaphore"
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
      # Seconds that the subscribers of an event, each with a result of its own, may take before everything else in the
      # process gets a turn, including the tasks that send the results.
      TIME_SLICE = 0.005
      DATALOADER = :__graphql_transport_dataloader
      # graphql-ruby ignores options that it does not know.
      INHERITED_OPTIONS = GraphQL::Subscriptions.instance_method(:initialize).parameters.map(&:last).freeze
      private_constant :DATALOADER, :INHERITED_OPTIONS
      OPAQUE = "it has neither a GlobalID nor a JSON form. Pass its id to trigger and load it in the " \
               "subscription's update method, or pass a Hash. For Active Record objects in a Rails app without " \
               "Active Job, require \"global_id/railtie\" in config/application.rb. Without Rails, add the " \
               "globalid gem, set GlobalID.app, and include GlobalID::Identification in the model"

      attr_reader :broker, :connections

      # concurrency is how many subscribers' results of one event run at the same time. With shared_dataloader, a result
      # finds in the dataloader what those before it loaded for the same event. With reconnect_clients, clients that may
      # have missed an event, because the broker lost its connection, are disconnected, so that they connect again.
      def initialize(broker: Broker::Memory.new(default: true), concurrency: 1, shared_dataloader: false,
                     reconnect_clients: false, **rest)
        verify!(broker, concurrency, rest.keys - INHERITED_OPTIONS)
        super(**rest)
        @broker = broker
        @channel_prefix = "graphql-transport:event:#{@schema.name}:"
        @connections = Connections.new(broker, @schema.name)
        @concurrency = concurrency
        @shared_dataloader = shared_dataloader
        @queries = {} # subscription id => GraphQL::Query
        @events = {} # topic => { fingerprint => { event => true } }, so that removing one takes constant time
        Stats.track(self)
        broker.on_reconnect { interrupt_sessions } if reconnect_clients
      end

      def topic_count = @events.size

      def write_subscription(query, events)
        transport = query.context[:transport] or
          raise GraphQL::Error, "GraphQL::Transport::Subscriptions needs context[:transport] from a transport " \
                                "session. In a test, use GraphQL::Transport::Testing.subscribe"
        subscription_id = query.context[:subscription_id] ||= build_id
        return unless transport[:session].bind_subscription(transport[:operation_id], subscription_id)

        @queries[subscription_id] = query
        (query.context.namespace(:graphql_transport)[:events] ||= []).concat(events)
        events.each { |event| add_event(event) }
      end

      def execute_all(event, object)
        payload = GraphQL::Subscriptions::Serialize.dump(object)
        opaque = payload.include?('"#<') && find_opaque(object)
        raise GraphQL::Error, "cannot send #{opaque.class} to subscribers: #{OPAQUE}" if opaque

        after_commit { @broker.publish(@channel_prefix + Broker.utf8(event.topic), payload) }
      end

      # Closes the connections, of every process, to which connection_key gave this key.
      def disconnect(key)
        key = Connections.key(key)
        after_commit { @connections.disconnect(key) } # or on_connect could still find what the transaction revokes
      end

      def deliver(subscription_id, result) = deliver_json(subscription_id, JSON.generate(result.to_h))

      def read_subscription(subscription_id)
        query = @queries[subscription_id] or return
        dataloader = Fiber[DATALOADER]
        {
          query_string: query.query_string,
          variables: query.provided_variables,
          context: dataloader ? query.context.to_h.merge(dataloader: dataloader) : query.context.to_h,
          operation_name: query.operation_name
        }
      end

      def delete_subscription(subscription_id)
        query = @queries.delete(subscription_id) or return
        transport = query.context[:transport]
        transport[:session].unbind_subscription(transport[:operation_id], subscription_id)
        query.context.namespace(:graphql_transport)[:events].each { |event| remove_event(event) }
      end

      private

      # A connection with a key may have missed a disconnect.
      def interrupt_sessions
        subscribed = @queries.each_value.map { |query| query.context[:transport][:session] }
        Connections.close(subscribed | @connections.sessions, :interrupt)
      end

      # The updates run on other database connections, which do not see what a transaction changed until it ends.
      def after_commit
        return yield unless defined?(::ActiveRecord) && ::ActiveRecord.respond_to?(:after_all_transactions_commit)

        committed = false
        ::ActiveRecord.after_all_transactions_commit do
          yield
        rescue StandardError => e
          raise unless committed

          # Raised here, it would keep Active Record from calling what else waits for the commit, such as jobs.
          Console.error(self, e)
          ActiveSupport.error_reporter.report(e, handled: true, severity: :error)
        end
        committed = true
      end

      def verify!(broker, concurrency, unknown)
        raise ArgumentError, "unknown options: #{unknown.join(", ")}" if unknown.any?
        unless concurrency.is_a?(Integer) && concurrency.positive?
          raise ArgumentError, "concurrency must be an Integer of at least 1, got #{concurrency.inspect}"
        end
        return if %i[publish subscribe unsubscribe].all? { |name| broker.respond_to?(name) }

        raise ArgumentError, "broker must be a broker such as GraphQL::Transport::Broker::Redis.new(url: ...), " \
                             "got #{broker.class}"
      end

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
        topic = Broker.utf8(event.topic)
        new_topic = !@events.key?(topic)
        ((@events[topic] ||= {})[event.fingerprint] ||= {}.compare_by_identity)[event] = true
        @broker.subscribe(@channel_prefix + topic) { |payload| handle_event(topic, payload) } if new_topic
      end

      def remove_event(event)
        topic = Broker.utf8(event.topic)
        by_fingerprint = @events[topic] or return
        events = by_fingerprint[event.fingerprint]
        events&.delete(event)
        by_fingerprint.delete(event.fingerprint) if events && events.empty?
        return unless by_fingerprint.empty?

        @events.delete(topic)
        @broker.unsubscribe(@channel_prefix + topic)
      end

      def handle_event(topic, payload)
        by_fingerprint = @events[topic] or return
        object = Executor.wrap { GraphQL::Subscriptions::Serialize.load(payload) } # may query the database
        dataloaders = []
        Instrumentation.instrument("deliver", { topic: topic, failed: 0 }) do |event|
          event[:count] = run_updates(by_fingerprint.values) do |events|
            with_dataloader(dataloaders) do
              Executor.wrap { deliver_once(events.keys, object) } # which tells Rails.error about an error
            rescue StandardError => e
              event[:failed] += events.size
              fail_update(topic, e)
            end
          end
        end
      end

      # The other subscribers still get their results.
      def fail_update(topic, error)
        Fiber[DATALOADER] = nil # it may still have the jobs of the failed result
        Console.error(self, "Failed to deliver #{topic}", error)
        0
      end

      # Results that run at the same time cannot use the same dataloader, so each takes an idle one.
      def with_dataloader(idle)
        return yield unless @shared_dataloader

        Fiber[DATALOADER] = idle.pop || @schema.dataloader_class.new
        yield
      ensure
        idle << Fiber[DATALOADER] if Fiber[DATALOADER]
        Fiber[DATALOADER] = nil
      end

      # Returns the sum of the block's results when all have run, so that the next event cannot overtake this one.
      def run_updates(groups, &update)
        return in_turns(groups, &update).sum unless @concurrency > 1 && Async::Task.current?

        barrier = Async::Barrier.new
        semaphore = Async::Semaphore.new(@concurrency, parent: barrier)
        in_turns(groups) { |events| semaphore.async { update.call(events) } }.sum(&:wait)
      ensure
        barrier&.stop
      end

      def in_turns(groups)
        resumed_at = now
        groups.map do |events|
          resumed_at = let_others_run if now - resumed_at > TIME_SLICE
          yield(events)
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

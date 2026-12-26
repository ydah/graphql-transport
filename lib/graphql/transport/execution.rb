# frozen_string_literal: true

require "async"
require "console"

module GraphQL
  module Transport
    # Runs one operation for any transport.
    module Execution
      OPERATION_TYPES = %i[query mutation subscription].freeze

      # Whether a client's parsed JSON has the shape of a GraphQL request.
      def self.request?(payload)
        payload.is_a?(Hash) && query?(payload) &&
          %w[variables extensions].all? { |key| payload[key].nil? || payload[key].is_a?(Hash) } &&
          (payload["operationName"].nil? || text?(payload["operationName"]))
      end

      def self.query?(payload)
        text?(payload["query"]) || (payload["query"].nil? && !PersistedDocuments.id(payload).nil?)
      end
      private_class_method :query?

      # Some json versions parse "\udc00" into a string that is not valid UTF-8, which nothing can generate JSON from.
      def self.text?(value) = value.is_a?(String) && value.valid_encoding?

      # Returns the context of the client's operations, or nil or false when the application refuses the client.
      def self.connect(config, payload, request)
        Executor.verify!
        context = Executor.wrap { config.on_connect.call(payload, request) }
        return context if !context || context.is_a?(Hash)

        raise GraphQL::Error, "on_connect must return a Hash, or false or nil to refuse a client, got #{context.class}"
      end

      # Tells the application that a client is gone. context is nil if it did not accept the client. This has a task of
      # its own: the caller may have none, or may have to close other connections too. A server that stops waits for it.
      def self.disconnect(config, context)
        return unless config.on_disconnect && context

        Async::Task.run(Fiber.scheduler, annotation: "graphql-transport on_disconnect") do |task|
          task.defer_stop { Executor.wrap { config.on_disconnect.call(context) } }
        rescue StandardError => e
          Console.error(self, e)
        end
      end

      # Returns the response Hash. Without "data" the operation did not run.
      # Yields the type of an operation that is not allowed, for an answer other than an error.
      def self.run(config, payload, context:, allowed:)
        payload, refusal, type = check(config, payload, allowed)
        return (yield type if type && block_given?) || refusal if refusal

        execute(config.schema, payload, context)
      end

      # Runs the operations of one request together, so that they share a dataloader. Returns their responses in order.
      def self.run_all(config, payloads, context:, allowed:)
        checked = payloads.map { |payload| check(config, payload, allowed) }
        accepted = checked.filter_map { |payload, refusal| payload unless refusal }
        responses = accepted.empty? ? [] : execute_all(config.schema, accepted, context)
        checked.map { |_, refusal| refusal || responses.shift }
      end

      # Returns the payload with its query. If the operation cannot run, also the response, and the type if that is why.
      def self.check(config, payload, allowed)
        payload, error = PersistedDocuments.load(config, payload)
        return nil, { "errors" => [error] } if error

        type = disallowed_type(config.schema, payload, allowed)
        verify_subscriptions!(config.schema, payload) unless type
        [payload, (not_allowed(type) if type), type]
      end
      private_class_method :check

      # graphql-ruby would raise an error that does not name the cause.
      def self.verify_subscriptions!(schema, payload)
        return if schema.subscriptions.is_a?(Subscriptions) || !schema.subscription
        return unless disallowed_type(schema, payload, %i[query mutation])

        raise GraphQL::Error, "#{schema} needs `use GraphQL::Transport::Subscriptions` to run subscriptions"
      end
      private_class_method :verify_subscriptions!

      def self.execute(schema, payload, context)
        Instrumentation.instrument("operation", { operation_name: payload["operationName"] }) do |event|
          result = Executor.wrap { schema.execute(**options(payload, context)) }
          event.update(describe(result))
          result.to_h
        end
      end
      private_class_method :execute

      def self.execute_all(schema, payloads, context)
        Instrumentation.instrument("batch") do |event|
          queries = payloads.map { |payload| options(payload, context.dup) }
          results = Executor.wrap { schema.multiplex(queries, context: context.dup) }
          event[:operations] = results.map { |result| describe(result) }
          results.map(&:to_h)
        end
      end
      private_class_method :execute_all

      # For the events. graphql-ruby names the only operation of a document although the client did not.
      def self.describe(result)
        query = result.query
        { operation_name: query.operation_name, operation_type: query.selected_operation&.operation_type,
          errors: result.to_h.fetch("errors", []).size }
      end
      private_class_method :describe

      def self.options(payload, context)
        { query: payload["query"], variables: payload["variables"], operation_name: payload["operationName"],
          context: context, validate: payload.fetch(:validate, true) }
      end
      private_class_method :options

      def self.not_allowed(type) = { "errors" => [{ "message" => "#{type} operations are not allowed" }] }

      # The type of the operation when it is not an allowed one. Parses the query only when it has the keyword of such
      # a type; a query may also do without one.
      def self.disallowed_type(schema, payload, allowed)
        refused = OPERATION_TYPES - allowed
        return if refused.none? { |type| type == :query || payload["query"].include?(type.name) }

        query = GraphQL::Query.new(schema, payload["query"], operation_name: payload["operationName"])
        type = query.selected_operation&.operation_type
        type if type && !allowed.include?(type.to_sym)
      end
    end
  end
end

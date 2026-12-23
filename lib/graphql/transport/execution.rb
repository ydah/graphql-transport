# frozen_string_literal: true

module GraphQL
  module Transport
    # Runs one operation for any transport.
    module Execution
      OPERATION_TYPES = %i[query mutation subscription].freeze

      # Whether a client's parsed JSON has the shape of a GraphQL request.
      def self.request?(payload)
        payload.is_a?(Hash) && text?(payload["query"]) &&
          %w[variables extensions].all? { |key| payload[key].nil? || payload[key].is_a?(Hash) } &&
          (payload["operationName"].nil? || text?(payload["operationName"]))
      end

      # Some json versions parse "\udc00" into a string that is not valid UTF-8, which nothing can generate JSON from.
      def self.text?(value) = value.is_a?(String) && value.valid_encoding?

      # Returns the response Hash. Without "data" the operation did not run.
      def self.run(schema, payload, context:, allowed: OPERATION_TYPES)
        type = disallowed_type(schema, payload, allowed)
        return not_allowed(type) if type

        Instrumentation.instrument("operation", { operation_name: payload["operationName"] }) do |event|
          result = Executor.wrap do
            schema.execute(payload["query"], variables: payload["variables"],
                                             operation_name: payload["operationName"], context: context)
          end
          event[:operation_type] = result.query.selected_operation&.operation_type
          result.to_h
        end
      end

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

# frozen_string_literal: true

module GraphQL
  module Transport
    # Runs one operation for any transport.
    module Execution
      OPERATION_TYPES = %i[query mutation subscription].freeze

      # Whether a client's parsed JSON has the shape of a GraphQL request.
      def self.request?(payload)
        payload.is_a?(Hash) && payload["query"].is_a?(String) &&
          (payload["variables"].nil? || payload["variables"].is_a?(Hash)) &&
          (payload["operationName"].nil? || payload["operationName"].is_a?(String))
      end

      # Returns the response Hash. Without "data" the operation did not run.
      def self.run(schema, payload, context:, allowed: OPERATION_TYPES)
        if (type = disallowed_type(schema, payload, allowed))
          return { "errors" => [{ "message" => "#{type} operations are not allowed" }] }
        end

        Instrumentation.instrument("operation", { operation_name: payload["operationName"] }) do |event|
          result = schema.execute(payload["query"], variables: payload["variables"],
                                                    operation_name: payload["operationName"], context: context)
          event[:operation_type] = result.query.selected_operation&.operation_type
          result.to_h
        end
      end

      def self.disallowed_type(schema, payload, allowed)
        return if (OPERATION_TYPES - allowed).empty?

        query = GraphQL::Query.new(schema, payload["query"], operation_name: payload["operationName"])
        type = query.selected_operation&.operation_type
        type if type && !allowed.include?(type.to_sym)
      end
      private_class_method :disallowed_type
    end
  end
end

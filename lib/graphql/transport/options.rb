# frozen_string_literal: true

module GraphQL
  module Transport
    # Checks the options of the Rack endpoints, so that a mistake shows when the app boots and not at a request.
    module Options
      # What a browser sends as Origin: no path and no trailing slash, in lower case.
      ORIGIN = %r{\A(?:[a-z][a-z\d+.-]*://[^/A-Z\s,*]+|null)\z}
      # Not a String, whose include? would accept "https://app.example.co" for "https://app.example.com".
      ORIGINS = lambda do |value|
        next true if value == :any

        value.respond_to?(:all?) && value.all? { |origin| origin.is_a?(String) && ORIGIN.match?(origin) }
      end
      NUMBER = ->(value) { value.is_a?(Numeric) && !value.negative? }
      OPTIONAL_NUMBER = ->(value) { value.nil? || NUMBER.call(value) }
      CALLABLE = ->(value) { value.respond_to?(:call) }

      RULES = {
        schema: ["a GraphQL::Schema class", ->(value) { value.respond_to?(:execute) }],
        allowed_origins: ['an array of origins such as "https://app.example.com", or :any', ORIGINS],
        allowed_operations: ["an array of :query, :mutation and :subscription",
                             ->(value) { value.is_a?(Array) && (value - Execution::OPERATION_TYPES).empty? }],
        on_connect: ["callable", CALLABLE],
        on_revalidate: ["callable", ->(value) { value.nil? || CALLABLE.call(value) }],
        connection_init_timeout: ["a number", NUMBER],
        keepalive: ["a number", NUMBER],
        pong_timeout: ["a number", NUMBER],
        max_operations_per_connection: ["a number", NUMBER],
        max_message_bytes: ["a number", NUMBER],
        max_outbox: ["a number", NUMBER],
        max_upload_bytes: ["a number or nil", OPTIONAL_NUMBER],
        max_batch_size: ["a number or nil", OPTIONAL_NUMBER],
        revalidate_every: ["a number or nil", OPTIONAL_NUMBER]
      }.freeze
      NEEDS = { persisted_documents_only: :persisted_documents, revalidate_every: :on_revalidate }.freeze

      def self.verify!(options)
        options.each do |name, value|
          expected, rule = RULES[name]
          raise ArgumentError, "#{name} must be #{expected}, got #{value.inspect}" if rule && !rule.call(value)
        end
        NEEDS.each { |name, other| raise ArgumentError, "#{name} needs #{other}" if options[name] && !options[other] }
      end
    end
  end
end

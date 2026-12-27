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
      # With a lambda that takes another number of arguments, every connection would fail.
      CALLABLE_WITH = lambda do |count, value|
        next false unless value.respond_to?(:call)

        callable = value.respond_to?(:arity) ? value : value.method(:call)
        arity = callable.arity
        arity == count || (arity.negative? && ~arity <= count) || (callable.is_a?(Proc) && !callable.lambda?)
      end.curry
      # A text such as a file name also has [], which would find no document.
      DOCUMENTS = lambda do |value|
        if value.is_a?(Hash)
          next value.all? { |id, text| id.is_a?(String) && !id.start_with?("sha256:") && text.is_a?(String) }
        end

        value.nil? || (value.respond_to?(:[]) && !value.is_a?(String) && !value.is_a?(Array))
      end

      RULES = {
        schema: ["a GraphQL::Schema class", ->(value) { value.respond_to?(:execute) }],
        allowed_origins: ['an array of origins such as "https://app.example.com", or :any', ORIGINS],
        allowed_operations: ["an array of :query, :mutation and :subscription",
                             ->(value) { value.is_a?(Array) && (value - Execution::OPERATION_TYPES).empty? }],
        on_connect: ["callable with the payload and the request", CALLABLE_WITH[2]],
        on_revalidate: ["callable with the context", ->(value) { value.nil? || CALLABLE_WITH[1, value] }],
        on_disconnect: ["callable with the context", ->(value) { value.nil? || CALLABLE_WITH[1, value] }],
        connection_key: ["callable with the context", ->(value) { value.nil? || CALLABLE_WITH[1, value] }],
        connection_init_timeout: ["a number", NUMBER],
        keepalive: ["a number", NUMBER],
        pong_timeout: ["a number", NUMBER],
        max_operations_per_connection: ["a number", NUMBER],
        max_message_bytes: ["a number", NUMBER],
        max_outbox: ["a number", NUMBER],
        max_upload_bytes: ["a number or nil", OPTIONAL_NUMBER],
        max_batch_size: ["a number or nil", OPTIONAL_NUMBER],
        revalidate_every: ["a number or nil", OPTIONAL_NUMBER],
        persisted_documents: ['a Hash of document texts by id, without the prefix "sha256:", or a lambda', DOCUMENTS],
        register_document: ["callable with the id and the document",
                            ->(value) { value.nil? || CALLABLE_WITH[2, value] }]
      }.freeze
      NEEDS = { persisted_documents_only: :persisted_documents, validate_persisted_once: :persisted_documents,
                register_document: :persisted_documents, revalidate_every: :on_revalidate }.freeze
      # These two rely on documents that the application chose. validate_persisted_once would also remember, without a
      # limit, every document that a client sends.
      OWN_DOCUMENTS = %i[persisted_documents_only validate_persisted_once].freeze

      def self.verify!(options)
        options.each do |name, value|
          expected, rule = RULES[name]
          raise ArgumentError, "#{name} must be #{expected}, got #{value.inspect[0, 200]}" if rule && !rule.call(value)
        end
        verify_combinations!(options)
        return if !options[:connection_key] || options[:schema].subscriptions.is_a?(Subscriptions)

        raise ArgumentError, "connection_key needs `use GraphQL::Transport::Subscriptions` in the schema"
      end

      def self.verify_combinations!(options)
        NEEDS.each { |name, other| raise ArgumentError, "#{name} needs #{other}" if options[name] && !options[other] }
        return unless options[:register_document]

        OWN_DOCUMENTS.each do |name|
          raise ArgumentError, "#{name} does not work with register_document" if options[name]
        end
      end
      private_class_method :verify_combinations!
    end
  end
end

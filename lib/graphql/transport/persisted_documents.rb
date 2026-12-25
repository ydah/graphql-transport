# frozen_string_literal: true

require "digest"

module GraphQL
  module Transport
    # Finds the document of an operation that a client names instead of sending it.
    module PersistedDocuments
      # The messages and codes that Apollo's clients know.
      NOT_FOUND = { "message" => "PersistedQueryNotFound",
                    "extensions" => { "code" => "PERSISTED_QUERY_NOT_FOUND" } }.freeze
      NOT_SUPPORTED = { "message" => "PersistedQueryNotSupported",
                        "extensions" => { "code" => "PERSISTED_QUERY_NOT_SUPPORTED" } }.freeze

      # { schema => { document => whether it is valid } }, without keeping a schema that Rails has reloaded.
      VALID = ObjectSpace::WeakKeyMap.new
      private_constant :VALID

      # The documentId of the GraphQL over HTTP draft, or the hash that Apollo's clients send. An id that is a hash is
      # its hexadecimal digits alone.
      def self.id(payload)
        persisted = payload["extensions"]["persistedQuery"] if payload["extensions"].is_a?(Hash)
        id = payload["documentId"] || (persisted["sha256Hash"] if persisted.is_a?(Hash))
        id.delete_prefix("sha256:") if Execution.text?(id)
      end

      # Returns the payload with its query, or nil and an error. The Symbol :validate cannot come from a client.
      def self.load(config, payload)
        sent = payload["query"].to_s
        only = config.persisted_documents_only
        unless only || (sent.empty? && id(payload))
          register(config, id(payload), sent)
          return payload
        end

        id = id(payload) || Digest::SHA256.hexdigest(sent)
        return nil, NOT_SUPPORTED unless config.persisted_documents

        found = Executor.wrap { find(config, id) }
        found ? payload.merge(found) : [nil, NOT_FOUND]
      end

      # Without the check of the hash, a client could choose what the id of another client's document runs.
      def self.register(config, id, document)
        return unless id && config.register_document && id == Digest::SHA256.hexdigest(document)

        Executor.wrap { config.register_document.call(id, document) }
      end
      private_class_method :register

      def self.find(config, id)
        document = config.persisted_documents[id] or return
        known = config.validate_persisted_once && valid?(config.schema, document)
        { "query" => document, validate: !known }
      end
      private_class_method :find

      # Validates without a viewer. A document with a field that only some viewers see is not valid then, so that it
      # is validated for each of them.
      def self.valid?(schema, document)
        known = VALID[schema] ||= {}
        known.fetch(document) { known[document] = schema.validate(document).empty? }
      rescue StandardError # from a visible? that needs a viewer
        known[document] = false
      end
      private_class_method :valid?
    end
  end
end

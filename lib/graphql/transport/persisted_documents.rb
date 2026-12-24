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

      # The documentId of the GraphQL over HTTP draft, or the hash that Apollo's clients send. An id that is a hash is
      # its hexadecimal digits alone.
      def self.id(payload)
        persisted = payload["extensions"]["persistedQuery"] if payload["extensions"].is_a?(Hash)
        id = payload["documentId"] || (persisted["sha256Hash"] if persisted.is_a?(Hash))
        id.delete_prefix("sha256:") if Execution.text?(id)
      end

      # Returns the payload with its query, or nil and an error.
      def self.load(config, payload)
        sent = payload["query"].to_s
        only = config.persisted_documents_only
        return payload unless only || (sent.empty? && id(payload))

        id = id(payload) || Digest::SHA256.hexdigest(sent)
        return nil, NOT_SUPPORTED unless config.persisted_documents

        document = Executor.wrap { config.persisted_documents[id] }
        document ? payload.merge("query" => document) : [nil, NOT_FOUND]
      end

      def self.verify!(documents, only)
        raise ArgumentError, "persisted_documents_only needs persisted_documents" if only && !documents
      end
    end
  end
end

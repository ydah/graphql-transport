# frozen_string_literal: true

require "json"
require "rack"

module GraphQL
  module Transport
    module HTTP
      # A file that a client sent. to_h is what Active Storage attaches. The file is deleted when the operation ends.
      Upload = Data.define(:io, :filename, :content_type)

      # Resolvers get an Upload. JSON cannot hold one, so an operation in a JSON body cannot pass for a file.
      class UploadType < GraphQL::Schema::Scalar
        graphql_name "Upload"
        description "A file, sent as the GraphQL multipart request specification says"

        def self.coerce_input(value, _context)
          value.is_a?(Upload) ? value : raise(GraphQL::CoercionError, "Upload must be a file of a multipart request")
        end

        def self.coerce_result(_value, _context) = raise(GraphQL::Error, "Upload is only for arguments")
      end

      # Reads a request of the GraphQL multipart request specification.
      module Multipart
        class TooLarge < StandardError
        end

        class Invalid < StandardError
        end
        # Older versions of Rack have no BadRequest.
        INVALID = [Invalid, EOFError, JSON::ParserError, *Endpoint::INVALID_QUERY,
                   Rack::Multipart::MultipartPartLimitError,
                   (Rack::BadRequest if defined?(Rack::BadRequest))].compact.freeze

        # Counts what is read, because a request need not tell its length.
        class LimitedInput
          def initialize(input, limit)
            @input = input
            @limit = limit
          end

          def read(...)
            data = @input.read(...)
            @limit -= data.bytesize if data
            raise TooLarge if @limit.negative?

            data
          end
        end

        # Returns the GraphQL request with an Upload in every place that the map names, or nil when it is malformed.
        def self.parse(request, max_upload_bytes:, max_message_bytes:)
          raise TooLarge if request.content_length.to_i > max_upload_bytes

          request.set_header("rack.input", LimitedInput.new(request.body, max_upload_bytes))
          form = request.POST
          operations, map = json(form.values_at("operations", "map"), max_message_bytes)
          map.each do |name, paths|
            raise Invalid unless paths.is_a?(Array) && paths.all?(String)

            paths.each { |path| place(operations, path, upload(form[name])) }
          end
          operations
        rescue *INVALID
          nil
        end

        def self.delete_files(request)
          request.get_header("rack.tempfiles")&.each(&:close!)
        end

        def self.json(texts, max_bytes)
          raise Invalid unless texts.all? { |text| Execution.text?(text) }
          raise TooLarge if texts.sum(&:bytesize) > max_bytes

          values = texts.map { |text| JSON.parse(text) }
          values.all?(Hash) ? values : raise(Invalid)
        end
        private_class_method :json

        def self.upload(part)
          raise Invalid unless part.is_a?(Hash) && part[:tempfile]

          # Rack leaves the name in binary.
          filename = part[:filename].dup.force_encoding(Encoding::UTF_8).scrub
          Upload.new(io: part[:tempfile], filename: filename, content_type: part[:type])
        end
        private_class_method :upload

        # A path leads to a null in the variables.
        def self.place(operations, path, upload)
          *keys, last = path.split(".")
          raise Invalid unless keys.first == "variables"

          parent = keys.reduce(operations) { |value, key| value.fetch(key_of(value, key)) }
          last = key_of(parent, last)
          raise Invalid unless parent[last].nil?

          parent[last] = upload
        end
        private_class_method :place

        # The key as value, a Hash or an Array, takes it.
        def self.key_of(value, key)
          case value
          when Hash then return key if value.key?(key)
          when Array then return key.to_i if key.match?(/\A\d+\z/) && key.to_i < value.size
          end
          raise Invalid
        end
        private_class_method :key_of
      end
    end
  end
end

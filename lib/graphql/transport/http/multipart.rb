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

        # Returns the GraphQL request, or a batch of them, with an Upload in every place that the map names, or nil when
        # it is malformed. Adds every file it creates to files.
        def self.parse(request, files, max_upload_bytes:, max_message_bytes:)
          raise TooLarge if request.content_length.to_i > max_upload_bytes

          request.set_header("rack.input", LimitedInput.new(request.body, max_upload_bytes))
          form = read_form(request, files)
          operations, map = json(form.values_at("operations", "map"), max_message_bytes)
          verify_map(map)
          map.each do |name, paths|
            paths.each_with_index do |path, index|
              upload = upload(form[name])
              upload = upload.with(io: File.new(upload.io.path, "rb").tap { |io| files << io }) if index.positive?
              place(operations, path, upload)
            end
          end
          operations
        rescue Invalid, JSON::ParserError
          nil
        end

        # Places that share a file each open it, or the second one to read it would get nothing. So all places together
        # have the limit that Rack has for files.
        def self.verify_map(map)
          raise Invalid unless map.values.all? { |paths| paths.is_a?(Array) && paths.all?(String) }

          limit = Rack::Utils.multipart_file_limit
          raise Invalid if limit.positive? && map.values.sum(&:size) > limit
        end
        private_class_method :verify_map

        # Rack forgets the files of a form that it fails to read, and fails with all kinds of errors: a Content-Type
        # without a value is a NoMethodError.
        def self.read_form(request, files)
          key = "rack.multipart.tempfile_factory"
          create = request.get_header(key) || Rack::Multipart::Parser::TEMPFILE_FACTORY
          request.set_header(key, ->(*args) { create.call(*args).tap { |file| files << file } })
          request.POST
        rescue TooLarge
          raise
        rescue StandardError => e
          # The limit of parts is a SystemCallError too, but not one of the system.
          raise if e.is_a?(SystemCallError) && !e.is_a?(Rack::Multipart::MultipartPartLimitError)

          raise Invalid
        end
        private_class_method :read_form

        def self.json(texts, max_bytes)
          raise Invalid unless texts.all? { |text| Execution.text?(text) }
          raise TooLarge if texts.sum(&:bytesize) > max_bytes

          values = texts.map { |text| JSON.parse(text) }
          values.last.is_a?(Hash) ? values : raise(Invalid)
        end
        private_class_method :json

        def self.upload(part)
          raise Invalid unless part.is_a?(Hash) && part[:tempfile]

          # Rack leaves them in binary.
          filename, type = part.values_at(:filename, :type).map do |text|
            String.new(text, encoding: "UTF-8").scrub if text
          end
          Upload.new(io: part[:tempfile], filename: filename, content_type: type)
        end
        private_class_method :upload

        # A path leads to a null in the variables. In a batch it starts with the index of the operation.
        def self.place(operations, path, upload)
          *keys, last = path.split(".")
          raise Invalid unless keys[operations.is_a?(Array) ? 1 : 0] == "variables"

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

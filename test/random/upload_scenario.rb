# frozen_string_literal: true

require "stringio"
require "tmpdir"

# Sends requests with files, most of them damaged, to the HTTP endpoint. Whatever a client sends, the endpoint answers
# with a status that tells the client's mistake, hands only files to the resolver, and leaves no file behind.
class UploadScenario
  class Mutation < GraphQL::Schema::Object
    field :add, [String], null: false, resolve_legacy_instance_method: true do
      argument :files, [GraphQL::Transport::HTTP::UploadType, { null: true }]
    end

    def add(files:) = files.compact.map { |file| "#{file.filename} #{file.content_type} #{file.io.read.unpack1("H*")}" }
  end

  class Schema < GraphQL::Schema
    query TestApp::QueryType
    mutation Mutation
  end

  REQUESTS = 40
  STATUSES = [200, 400, 413, 415].freeze
  QUERY = "mutation($files: [Upload]!) { add(files: $files) }"
  NAMES = ["a.txt", "é.png", "", "a\\\"b", "../x", "\xFF", "a;b=c", "%22%0D"].map(&:b).freeze
  TYPES = ["text/plain", "text/plain; charset=nope", "text/plain; charset=utf-16", "", ";", "multipart/mixed", "é"]
          .map(&:b).freeze
  FIELDS = ["operations", "map", "0", "1", "0[]", "operations[a]", "map[]", "a[b][c]", "", "[", "é", "__proto__"]
           .map(&:b).freeze
  PATHS = %w[variables.files.0 variables.files.1 variables.files.99999999999999999999 variables.files variables
             variables.files.-1 variables.files.0.0 query extensions . ..].push("", "\u0000", "variables..").freeze
  JUNK = ["\r\n", "--X", "--X--", "\0", "\xFF\xFE", "\"", "{", "[" * 200, "\\udc00", "Content-Disposition: form-data",
          "; filename=\"", "; filename*=UTF-8''%ff", "name=\"operations\"", "Content-Transfer-Encoding: base64\r\n"]
         .map(&:b).freeze
  Part = Struct.new(:field, :content, :filename, :type) do
    def to_s
      head = "Content-Disposition: form-data; name=\"#{field}\"".b
      head << "; filename=\"" << filename << "\"" if filename
      head << "\r\nContent-Type: " << type if type
      "--X\r\n".b << head << "\r\n\r\n" << content << "\r\n"
    end
  end

  def initialize(seed)
    @random = Random.new(seed)
    @app = GraphQL::Transport::HTTP::App.new(schema: Schema, allowed_origins: [], max_message_bytes: 2_000,
                                             max_upload_bytes: 6_000)
  end

  # Returns what went wrong.
  def run
    # Other programs have such files in the shared directory too.
    shared = ENV.fetch("TMPDIR", nil)
    Dir.mktmpdir do |dir|
      ENV["TMPDIR"] = dir
      problems = Array.new(REQUESTS) { chance(0.2) ? check_valid : check_damaged }.compact
      left = Dir.children(dir)
      problems << "#{left.size} files left" if left.any?
      problems
    ensure
      ENV["TMPDIR"] = shared
    end
  end

  private

  def check_valid
    contents = Array.new(@random.rand(1..3)) { @random.bytes(@random.rand(0..500)) }
    status, body = send_request(form(contents.map { |content| Part.new(nil, content, "a.txt", "text/plain") }))
    added = contents.map { |content| "a.txt text/plain #{content.unpack1("H*")}" }
    "a valid request got #{status} #{body}" unless [status, body] == [200, JSON.generate({ data: { add: added } })]
  end

  def check_damaged
    body = damaged_body
    status, response = send_request(body, damaged_headers(body))
    JSON.parse(response) if status == 200
    "#{status} for #{body.inspect}" unless STATUSES.include?(status)
  rescue StandardError => e
    "#{e.class}: #{e.message[0, 200]} for #{body.inspect[0, 1_500]}"
  end

  def damaged_body
    files = Array.new(@random.rand(0..3)) do
      Part.new(nil, @random.bytes(@random.rand(0..3_000)), chance(0.9) ? pick(NAMES) : nil, pick(TYPES))
    end
    parts = form(files)
    @random.rand(0..2).times { change(parts) }
    body = "#{parts.join}--X--\r\n".b
    @random.rand(0..3).times { damage(body) } if chance(0.6)
    body
  end

  def form(files)
    files.each_with_index { |part, i| part.field = i.to_s }
    operations = { query: QUERY, variables: { files: [nil] * files.size } }
    map = files.each_index.to_h { |i| [i.to_s, ["variables.files.#{i}"]] }
    [Part.new("operations", JSON.generate(operations).b), Part.new("map", JSON.generate(map).b), *files]
  end

  def change(parts)
    part = pick(parts) or return
    pick([
           -> { parts.delete(part) }, -> { parts.insert(@random.rand(0..parts.size), part.dup) },
           -> { part.field = pick(FIELDS) }, -> { part.filename = pick(NAMES) }, -> { parts.shuffle!(random: @random) },
           -> { parts.find { |other| other.field == "map" }&.content = damaged_map }
         ]).call
  end

  def damaged_map
    value = pick([nil, 1, "x", [], {}, [["variables.files.0"]], { "0" => nil }, { "0" => [nil] }, { "9" => [] }, false])
    value ||= { pick(FIELDS).dup.force_encoding("UTF-8") => Array.new(@random.rand(0..3)) { pick(PATHS) } }
    JSON.generate(value).b
  end

  def damage(body)
    at = @random.rand(0..body.bytesize)
    case @random.rand(4)
    when 0 then body.slice!(at, @random.rand(1..50))
    when 1 then body.insert(at, pick(JUNK))
    when 2 then body.setbyte(at, @random.rand(256)) if at < body.bytesize
    when 3 then body.slice!(at..)
    end
  end

  def damaged_headers(body)
    length = pick([body.bytesize, body.bytesize, body.bytesize, nil, 0, 10, body.bytesize + 10, "x", "-5"])
    type = pick([*Array.new(12, "boundary=X"), "", "boundary=", "boundary=\"X\"", "boundary=Y",
                 "boundary=X; boundary=Y",
                 "boundary=#{"X" * 100}", "boundary", "boundary=\xFF".b, "charset=x; boundary=X"])
    { "CONTENT_LENGTH" => length&.to_s, "CONTENT_TYPE" => "multipart/form-data; #{type}" }
  end

  def send_request(body, headers = {})
    body = body.join << "--X--\r\n" if body.is_a?(Array)
    env = Rack::MockRequest.env_for("/", method: "POST", input: body,
                                         "CONTENT_TYPE" => "multipart/form-data; boundary=X",
                                         "HTTP_GRAPHQL_REQUIRE_PREFLIGHT" => "1", **headers)
    status, _, response = @app.call(env)
    [status, response.join]
  end

  def chance(probability) = @random.rand < probability # rubocop:disable Naming/PredicateMethod
  def pick(values) = values.sample(random: @random)
end

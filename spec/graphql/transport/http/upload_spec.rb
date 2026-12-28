# frozen_string_literal: true

require "digest"
require "stringio"

RSpec.describe "uploads to GraphQL::Transport::HTTP::App" do
  files_input = Class.new(GraphQL::Schema::InputObject) do
    graphql_name "FilesInput"
    argument :files, [GraphQL::Transport::HTTP::UploadType, { null: true }]
  end
  mutation = Class.new(GraphQL::Schema::Object) do
    graphql_name "Mutation"
    field :add, [String], null: false, resolve_legacy_instance_method: true do
      argument :file, GraphQL::Transport::HTTP::UploadType, required: false
      argument :input, files_input, required: false
    end

    def add(file: nil, input: { files: [] })
      [file, *input[:files]].compact.map do |upload|
        context[:seen]&.push(upload)
        "#{upload.filename} #{upload.content_type} #{upload.io.read}"
      end
    end
  end
  query = Class.new(GraphQL::Schema::Object) do
    graphql_name "Query"
    field :ping, String
  end
  schema = Class.new(GraphQL::Schema) do
    query(query)
    mutation(mutation)
  end

  document = "mutation($file: Upload, $input: FilesInput) { add(file: $file, input: $input) }"
  preflight = { "HTTP_GRAPHQL_REQUIRE_PREFLIGHT" => "1" }
  let(:seen) { [] }

  define_method(:app) do |**options|
    context = { seen: seen }
    GraphQL::Transport::HTTP::App.new(schema: schema, allowed_origins: ["https://app.example"],
                                      on_connect: ->(_, _) { context }, max_upload_bytes: 10_000, **options)
  end

  def part(name, content, filename: nil, type: nil)
    disposition = "Content-Disposition: form-data; name=\"#{name}\"#{"; filename=\"#{filename}\"" if filename}\r\n"
    "--X\r\n#{disposition}#{"Content-Type: #{type}\r\n" if type}\r\n#{content}\r\n"
  end

  def request(app, *parts, headers: {})
    env = Rack::MockRequest.env_for("/", method: "POST", input: "#{parts.join}--X--\r\n",
                                         "CONTENT_TYPE" => "multipart/form-data; boundary=X", **headers)
    status, _, body = app.call(env)
    [status, body.join]
  end

  define_method(:operations) do |variables|
    part("operations", JSON.generate({ query: document, variables: variables }))
  end

  def map(value) = part("map", JSON.generate(value))

  it "puts the files in place of the nulls that the map names, and deletes them afterwards" do
    places = { "0" => ["variables.file", "variables.input.files.1", "variables.input.files.2"],
               "1" => ["variables.input.files.0"] }
    status, body = request(app, operations({ file: nil, input: { files: [nil, nil, nil] } }), map(places),
                           part("0", "one", filename: "é.txt", type: "text/plain"),
                           part("1", "two", filename: "b", type: "image/png"), headers: preflight)
    expect([status, JSON.parse(body)])
      .to eq([200, { "data" => { "add" => ["é.txt text/plain one", "b image/png two",
                                           *(["é.txt text/plain one"] * 2)] } }])
    expect(seen.first.to_h.keys).to eq(%i[io filename content_type])
    expect(seen.map(&:io)).to all(be_closed)
  end

  it "puts the files into the operations of a batch" do
    batch = Array.new(2) { { query: document, variables: { file: nil } } } << { query: "{ __typename }" }
    places = { "0" => ["0.variables.file"], "1" => ["1.variables.file"] }
    parts = [part("operations", JSON.generate(batch)), map(places),
             part("0", "one", filename: "a", type: "x/y"), part("1", "two", filename: "b", type: "x/y")]
    status, body = request(app(max_batch_size: 3), *parts, headers: preflight)
    expect([status, JSON.parse(body)]).to eq([200, [{ "data" => { "add" => ["a x/y one"] } },
                                                    { "data" => { "add" => ["b x/y two"] } },
                                                    { "data" => { "__typename" => "Query" } }]])
    expect(seen.map(&:io)).to all(be_closed)
    expect(request(app(max_batch_size: 2), *parts, headers: preflight)).to match([400, /At most 2/])
    expect(request(app, *parts, headers: preflight)).to match([400, /takes no batches/])
    wrong = ["variables.file", "0", "0.variables", "2.variables.file", "3.variables.file", "0.query"]
    statuses = wrong.map do |path|
      request(app(max_batch_size: 3), parts[0], map({ "0" => [path] }), parts[2], headers: preflight).first
    end
    expect(statuses).to all(eq(400))
  end

  it "limits the places that share a file, because each one opens it" do
    limit = Rack::Utils.multipart_file_limit
    places = Array.new(limit + 1) { |i| "variables.input.files.#{i}" }
    files = %w[0 1].map { |name| part(name, "x", filename: name) }
    statuses = [limit, limit + 1].map do |size|
      paths = places.first(size).partition.with_index { |_, i| i.even? }
      request(app(max_upload_bytes: 20_000), operations({ input: { files: [nil] * size } }),
              map({ "0" => paths[0], "1" => paths[1] }), *files, headers: preflight).first
    end
    expect(statuses).to eq([200, 400])
  end

  it "refuses what another site's page can send without a CORS request" do
    parts = [operations({ file: nil }), map({ "0" => ["variables.file"] }), part("0", "x", filename: "a")]
    expect(request(app(allowed_origins: :any), *parts)).to match([400, /needs the header GraphQL-Require-Preflight/])
    expect(request(app, *parts, headers: { "HTTP_ORIGIN" => "https://evil.example", **preflight }).first).to eq(403)
    expect(request(app, *parts, headers: { "HTTP_APOLLO_REQUIRE_PREFLIGHT" => "true" }).first).to eq(200)
    expect(request(app(max_upload_bytes: nil), *parts, headers: preflight).first).to eq(415)
  end

  it "does not read the files of a client that on_connect rejects" do
    input = StringIO.new("x" * 100)
    env = Rack::MockRequest.env_for("/", method: "POST", input: input, **preflight,
                                         "CONTENT_TYPE" => "multipart/form-data; boundary=X")
    expect(app(on_connect: ->(_, _) {}).call(env).first).to eq(403)
    expect(input.pos).to eq(0)
  end

  it "limits the request by what it reads, and the GraphQL request in it on its own" do
    parts = [operations({ file: nil }), map({ "0" => ["variables.file"] }), part("0", "x" * 10_000, filename: "a")]
    expect(request(app, *parts, headers: preflight).first).to eq(413)
    expect(request(app, *parts, headers: { "CONTENT_LENGTH" => nil, **preflight }).first).to eq(413)
    expect(request(app(max_upload_bytes: 20_000), *parts, headers: { "CONTENT_LENGTH" => nil, **preflight }).first)
      .to eq(200)
    expect(request(app(max_upload_bytes: 20_000, max_message_bytes: 50), *parts, headers: preflight).first).to eq(413)
  end

  it "takes a request that has exactly the size of its limits" do
    texts = [JSON.generate({ query: document, variables: { file: nil } }), JSON.generate({ "0" => ["variables.file"] })]
    parts = [part("operations", texts[0]), part("map", texts[1]), part("0", "x", filename: "a")]
    size = "#{parts.join}--X--\r\n".bytesize
    { max_upload_bytes: size, max_message_bytes: texts.sum(&:bytesize) }.each do |name, limit|
      statuses = [limit, limit - 1].map { |bytes| request(app(name => bytes), *parts, headers: preflight).first }
      expect(statuses).to eq([200, 413]), name.to_s
    end
  end

  it "does not read a request that says that it is too large" do
    input = StringIO.new("x" * 100)
    env = Rack::MockRequest.env_for("/", method: "POST", input: input, **preflight, "CONTENT_LENGTH" => "10001",
                                         "CONTENT_TYPE" => "multipart/form-data; boundary=X")
    expect(app.call(env).first).to eq(413)
    expect(input.pos).to eq(0)
  end

  it "answers a malformed request with 400" do
    file = part("0", "x", filename: "a")
    ok = operations({ file: nil, input: { files: [nil] } })
    requests = [
      [], [ok], [ok, part("map", "{"), file], [ok, map([]), file], [ok, map({ "0" => "variables.file" }), file],
      [part("operations", "[]"), map({}), file], [part("operations", "\xFF"), map({}), file],
      [ok, map({ "0" => ["variables.file"] })], [ok, map({ "0" => ["variables.file"] }), part("0", "text")],
      [ok, map({ "0" => ["variables.file"] }), part("0[a]", "text")],
      *["", ".", "query", "variables", "variables.nope", "variables.file.x", "variables.input.files.1",
        "variables.input.files.-1", "variables.input.files.x", "variables.input", "variables.input.files.0.0"]
        .map { |path| [ok, map({ "0" => [path] }), file] },
      [ok, map({ "0" => %w[variables.file variables.file] }), file], [ok, map({ "0" => [1] }), file],
      [part("operations", JSON.generate({ query: "{ ping }", extensions: { a: nil } })),
       map({ "0" => ["extensions.a"] }), file]
    ]
    requests.each do |parts|
      status, body = request(app, *parts,
                             headers: { "HTTP_ACCEPT" => "application/graphql-response+json", **preflight })
      expect([status, body]).to match([400, /Invalid GraphQL multipart request/]), parts.join.inspect
    end
  end

  it "answers what Rack fails on with 400, and deletes the files it had read" do
    created = []
    factory = ->(_name, _type) { Tempfile.new("upload").tap { |file| created << file } }
    file = part("0", "x", filename: "a", type: "text/plain")
    [part("1", "x", type: ""), part("1", "x", type: "text/plain; charset=utf-16"), "--X\r\ncut off"].each do |broken|
      headers = { "rack.multipart.tempfile_factory" => factory, **preflight }
      expect(request(app, operations({ file: nil }), file, broken, headers: headers).first).to eq(400), broken
    end
    expect(created.size).to eq(3)
    expect(created.map(&:path)).to all(be_nil)
    too_many = part("1", "", filename: "a") * (Rack::Utils.multipart_file_limit + 1)
    expect(request(app(max_upload_bytes: 100_000), too_many, headers: preflight).first).to eq(400)
  end

  it "passes on that the disk is full" do
    headers = { "rack.multipart.tempfile_factory" => ->(*) { raise Errno::ENOSPC }, **preflight }
    expect { request(app, part("0", "x", filename: "a"), headers: headers) }.to raise_error(Errno::ENOSPC)
  end

  it "does not take anything else for a file" do
    env = Rack::MockRequest.env_for("/", method: "POST", "CONTENT_TYPE" => "application/json",
                                         input: JSON.generate({ query: document, variables: { file: "/etc/passwd" } }))
    expect(app.call(env).last.join).to include("Upload must be a file of a multipart request")
    expect(seen).to be_empty
  end
end

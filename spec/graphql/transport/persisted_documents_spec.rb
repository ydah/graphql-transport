# frozen_string_literal: true

require "digest"

RSpec.describe GraphQL::Transport::PersistedDocuments do
  hash = Digest::SHA256.hexdigest("{ viewer }")
  not_found = { "errors" => [{ "message" => "PersistedQueryNotFound",
                               "extensions" => { "code" => "PERSISTED_QUERY_NOT_FOUND" } }] }
  let(:documents) do
    { hash => "{ viewer }", "echo" => 'mutation { echo(text: "a") }',
      "greeted" => "subscription { greeted { greeting } }" }
  end

  def app(**)
    GraphQL::Transport::HTTP::App.new(schema: TestApp::Schema, allowed_origins: [],
                                      on_connect: ->(*) { { user: "alice" } }, **)
  end

  def post(payload, **options)
    env = Rack::MockRequest.env_for("/", method: "POST", input: JSON.generate(payload),
                                         "CONTENT_TYPE" => "application/json")
    status, _, body = app(persisted_documents: documents, **options).call(env)
    [status, JSON.parse(body.join)]
  end

  def get(params)
    status, _, body = app(persisted_documents: documents)
                      .call(Rack::MockRequest.env_for("/?#{Rack::Utils.build_query(params)}"))
    [status, JSON.parse(body.join)]
  end

  viewer = [200, { "data" => { "viewer" => "alice" } }]

  it "runs the document that the client names, in every form clients use" do
    apollo = { persistedQuery: { version: 1, sha256Hash: hash } }
    [{ documentId: hash }, { documentId: "sha256:#{hash}" }, { extensions: apollo },
     { query: "", documentId: hash }].each { |payload| expect(post(payload)).to eq(viewer), payload.to_s }
    expect(get({ documentId: hash })).to eq(viewer)
    expect(get({ extensions: JSON.generate(apollo) })).to eq(viewer)
  end

  it "does not run a mutation from a GET" do
    expect(get({ documentId: "echo" }).first).to eq(405)
  end

  it "looks a document up with a lambda" do
    lookup = ->(id) { "{ ping }" if id == "x" }
    expect(post({ documentId: "x" }, persisted_documents: lookup).last).to eq({ "data" => { "ping" => "pong" } })
    expect(post({ documentId: "y" }, persisted_documents: lookup).last).to eq(not_found)
  end

  it "answers what Apollo's clients expect for an unknown hash and without documents" do
    expect(post({ documentId: "nope" })).to eq([200, not_found])
    _, body = post({ documentId: hash }, persisted_documents: nil)
    expect(body.dig("errors", 0, "message")).to eq("PersistedQueryNotSupported")
  end

  it "refuses an id that is not text" do
    [{ documentId: 1 }, { documentId: nil }, { extensions: { persistedQuery: "x" } },
     { extensions: { persistedQuery: { sha256Hash: [] } } }, { extensions: 1, documentId: hash }]
      .each { |payload| expect(post(payload).first).to eq(400), payload.to_s }
  end

  it "runs any other document too, unless only persisted ones are allowed" do
    [{ query: "{ ping }" }, { query: "{ ping }", documentId: hash }]
      .each { |payload| expect(post(payload).last).to eq({ "data" => { "ping" => "pong" } }), payload.to_s }
    expect(post({ query: "" }).last["errors"].first["message"]).to eq("Unexpected end of document")
    only = { persisted_documents_only: true }
    [{ query: "{ ping }" }, { query: "" }, { query: "{ ping }", documentId: "nope" }]
      .each { |payload| expect(post(payload, **only).last).to eq(not_found), payload.to_s }
    expect(post({ query: "{ viewer }" }, **only)).to eq(viewer)
    expect(post({ query: "{ ping }", documentId: hash }, **only)).to eq(viewer)
    expect { app(persisted_documents_only: true) }.to raise_error(ArgumentError, /needs persisted_documents/)
  end

  it "keeps a document that comes with its SHA-256" do
    store = {}
    options = { persisted_documents: store, register_document: ->(id, document) { store[id] = document } }
    apollo = { persistedQuery: { version: 1, sha256Hash: hash } }
    expect(post({ extensions: apollo }, **options).last).to eq(not_found)
    expect(post({ query: "{ viewer }" }, **options)).to eq(viewer)
    expect(post({ query: "{ ping }", extensions: apollo }, **options).last).to eq({ "data" => { "ping" => "pong" } })
    expect(store).to be_empty

    expect(post({ query: "{ viewer }", extensions: apollo }, **options)).to eq(viewer)
    expect(store).to eq({ hash => "{ viewer }" })
    expect(post({ extensions: apollo }, **options)).to eq(viewer)
    expect(post({ query: "{ viewer }", extensions: apollo })).to eq(viewer)
  end

  describe "validate_persisted_once" do
    let(:schema) do
      admin_field = Class.new(GraphQL::Schema::Field) { def visible?(context) = super && context.fetch(:admin) }
      query_type = Class.new(TestApp::QueryType) do
        graphql_name "Query"
        field_class admin_field
        field :secret, String, resolve_legacy_instance_method: true

        def secret = "s"
      end
      Class.new(TestApp::Schema) { query query_type }
    end
    let(:documents) do
      { "ping" => "{ ping }", "echo" => "mutation ($text: String!) { echo(text: $text) }",
        "secret" => "{ secret }", "wrong" => "{ pong }" }
    end

    before { allow(GraphQL::StaticValidation::ValidationContext).to receive(:new).and_call_original }

    def run(payload, context: { admin: false }, **options)
      config = GraphQL::Transport::HTTP::Config.new(schema: schema, allowed_origins: [],
                                                    persisted_documents: documents, **options)
      GraphQL::Transport::Execution.run(config, payload, context: context, allowed: config.allowed_operations)
    end

    def once(id, **) = run({ "documentId" => id }, validate_persisted_once: true, **)

    def expect_validations(count)
      expect(GraphQL::StaticValidation::ValidationContext).to have_received(:new).exactly(count).times
    end

    it "validates a document the first time only, and the variables each time" do
      3.times { expect(once("ping")).to eq("data" => { "ping" => "pong" }) }
      expect_validations(1)
      %w[a b].each do |text|
        payload = { "documentId" => "echo", "variables" => { "text" => text } }
        expect(run(payload, validate_persisted_once: true)).to eq("data" => { "echo" => text })
      end
      expect(once("echo").dig("errors", 0, "message")).to match(/Variable \$text of type String! was provided invalid/)
      expect_validations(2)
    end

    it "validates for each viewer a document with a field that not everybody sees" do
      2.times do
        expect(once("secret", context: { admin: true })).to eq("data" => { "secret" => "s" })
        expect(once("secret").dig("errors", 0, "message")).to eq("Field 'secret' doesn't exist on type 'Query'")
      end
    end

    it "reports the errors of an invalid document each time" do
      2.times { expect(once("wrong").dig("errors", 0, "message")).to start_with("Field 'pong' doesn't exist") }
    end

    it "validates every time without the option, and whatever else a client sends" do
      2.times { run({ "documentId" => "ping" }) }
      expect_validations(2)
      2.times { run({ "query" => "{ ping }", "validate" => false }, validate_persisted_once: true) }
      expect_validations(4)
      expect { app(validate_persisted_once: true) }.to raise_error(ArgumentError, /needs persisted_documents/)
    end
  end

  describe "over the other transports", :async do
    include SessionHelpers

    it "works over a WebSocket" do
      socket = acknowledged(persisted_documents: documents, persisted_documents_only: true)
      socket.send_json(id: "1", type: "subscribe", payload: { documentId: "greeted" })
      expect(socket.receive).to eq("id" => "1", "type" => "next",
                                   "payload" => { "data" => { "greeted" => { "greeting" => "hello" } } })
      subscribe(socket, "2", "{ ping }")
      expect(socket.receive).to eq("id" => "2", "type" => "error", "payload" => not_found["errors"])
    end

    it "works over Server-Sent Events" do
      sse = GraphQL::Transport::SSE::App.new(schema: TestApp::Schema, allowed_origins: [],
                                             persisted_documents: documents, persisted_documents_only: true)
      { hash => { "data" => { "viewer" => "" } }, "nope" => not_found }.each do |id, expected|
        env = Rack::MockRequest.env_for("/?documentId=#{id}", "HTTP_ACCEPT" => "text/event-stream")
        expect(sse.call(env).last.read).to eq("event: next\ndata: #{JSON.generate(expected)}\n\n")
      end
    end
  end
end

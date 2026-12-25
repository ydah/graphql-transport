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
    only = { persisted_documents_only: true }
    [{ query: "{ ping }" }, { query: "" }, { query: "{ ping }", documentId: "nope" }]
      .each { |payload| expect(post(payload, **only).last).to eq(not_found), payload.to_s }
    expect(post({ query: "{ viewer }" }, **only)).to eq(viewer)
    expect(post({ query: "{ ping }", documentId: hash }, **only)).to eq(viewer)
    expect { app(persisted_documents_only: true) }.to raise_error(ArgumentError, /needs persisted_documents/)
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

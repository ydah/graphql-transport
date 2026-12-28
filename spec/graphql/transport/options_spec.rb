# frozen_string_literal: true

RSpec.describe GraphQL::Transport::Options do
  apps = [GraphQL::Transport::WebSocket::App, GraphQL::Transport::SSE::App, GraphQL::Transport::HTTP::App]

  def build(app, **options) = app.new(schema: TestApp::Schema, allowed_origins: [], **options)

  apps.each do |app|
    it "refuses wrong values when #{app} is built" do
      [
        # As a String, it would allow every origin that is a part of it, such as https://app.example.co.
        { allowed_origins: "https://app.example.com" }, { allowed_origins: nil }, { allowed_origins: [nil] },
        { allowed_origins: ["*"] }, { allowed_origins: [:null] }, { allowed_origins: ["https://app.example.com/"] },
        { allowed_origins: ["app.example.com"] }, { allowed_origins: ["https://App.example.com"] },
        { allowed_origins: ["https://a.example.com,https://b.example.com"] },
        { allowed_operations: ["query"] }, { allowed_operations: :query }, { allowed_operations: %i[queries] },
        { schema: "TestApp::Schema" }, { on_connect: {} }, { max_message_bytes: "65536" }, { max_message_bytes: -1 }
      ].each do |options|
        expect { build(app, **options) }
          .to raise_error(ArgumentError,
                          /\A#{options.keys.first} must be .*, got #{Regexp.escape(options.values.first.inspect)}\z/)
      end
    end

    it "takes any origin that a browser may send to #{app}" do
      origins = ["https://app.example.com", "http://localhost:3000", "http://[::1]:3000", "chrome-extension://abc",
                 "null"]
      [origins, origins.to_set, [], :any].each do |allowed_origins|
        expect(build(app, allowed_origins: allowed_origins)).to respond_to(:call)
      end
    end
  end

  it "names no more than the start of a long value" do
    expect { build(apps[2], schema: "x" * 1000) }
      .to raise_error(ArgumentError, "schema must be a GraphQL::Schema class, got \"#{"x" * 199}")
  end

  it "refuses numbers that are texts, as from an environment variable, and lets those be nil that may be" do
    names = %i[connection_init_timeout keepalive pong_timeout max_operations_per_connection max_outbox]
    names.product(["25", nil]) do |name, value|
      message = "#{name} must be a number, got #{value.inspect}"
      expect { build(apps[0], name => value) }.to raise_error(ArgumentError, message)
    end
    { revalidate_every: 0, max_upload_bytes: 2, max_batch_size: 2 }.each do |name, app|
      message = "#{name} must be a number or nil, got \"5\""
      expect { build(apps[app], name => "5") }.to raise_error(ArgumentError, message)
    end
    options = { revalidate_every: 5, on_revalidate: true }
    expect do
      build(apps[1], **options)
    end.to raise_error(ArgumentError, "on_revalidate must be callable with the context, got true")
    expect(build(apps[0], keepalive: 0, pong_timeout: 0.5, revalidate_every: nil)).to respond_to(:call)
  end

  it "refuses callbacks that take another number of arguments, and takes every callable that fits" do
    fixed = Class.new { def call(payload, request) = { payload: payload, request: request } }.new
    [->(_payload) { {} }, -> { {} }, ->(_a, _b, _c) { {} }].each do |on_connect|
      expect { build(apps[2], on_connect: on_connect) }
        .to raise_error(ArgumentError, /\Aon_connect must be callable with the payload and the request/)
    end
    [->(*) { {} }, ->(_a, _b = 1) { {} }, ->(_a, _b, _c = 1) { {} }, proc {
      {}
    }, fixed, fixed.method(:call)].each do |on_connect|
      expect(build(apps[2], on_connect: on_connect)).to respond_to(:call)
    end
    expect { build(apps[0], revalidate_every: 5, on_revalidate: -> {}) }
      .to raise_error(ArgumentError, /\Aon_revalidate must be callable with the context/)
    expect { build(apps[1], on_disconnect: -> {}) }
      .to raise_error(ArgumentError, /\Aon_disconnect must be callable with the context/)
  end

  it "refuses documents that no id would find" do
    apollo_manifest = { "version" => 1, "operations" => [{ "id" => "a", "name" => "Ping", "body" => "{ ping }" }] }
    ["persisted.json", Pathname("persisted.json"), ["{ ping }"], { a: "{ ping }" }, { "sha256:a" => "{ ping }" },
     apollo_manifest]
      .each do |documents|
        expect { build(apps[2], persisted_documents: documents) }
          .to raise_error(ArgumentError, /\Apersisted_documents must be a Hash of document texts by id/)
      end
    [{ "a" => "{ ping }" }, {}, ->(_id) {}, nil].each do |documents|
      expect(build(apps[2], persisted_documents: documents)).to respond_to(:call)
    end
  end

  it "refuses to keep documents of clients where the application's own are expected" do
    register = ->(_id, _document) {}
    expect { build(apps[2], register_document: register) }
      .to raise_error(ArgumentError, "register_document needs persisted_documents")
    expect { build(apps[2], persisted_documents: {}, register_document: {}) }
      .to raise_error(ArgumentError, /\Aregister_document must be callable with the id and the document/)
    %i[persisted_documents_only validate_persisted_once].product(apps) do |name, app|
      expect { build(app, persisted_documents: {}, register_document: register, name => true) }
        .to raise_error(ArgumentError, "#{name} does not work with register_document")
    end
  end

  it "refuses wrong options of the subscriptions" do
    {
      { shared_dataloaders: true } => /unknown options: shared_dataloaders/, { broker: nil } => /broker must be/,
      { broker: "redis://localhost" } => /broker must be .*, got String/, { concurrency: 0 } => /concurrency must be/,
      { concurrency: "2" } => /concurrency must be an Integer of at least 1, got "2"/
    }.each do |options, message|
      expect { Class.new(GraphQL::Schema) { use GraphQL::Transport::Subscriptions, **options } }
        .to raise_error(ArgumentError, message)
    end
    options = { validate_update: false, broadcast: true, default_broadcastable: true }
    schema = Class.new(GraphQL::Schema) { use GraphQL::Transport::Subscriptions, **options }
    expect(schema.subscriptions).to be_a(GraphQL::Transport::Subscriptions)
  end

  describe "a mistake that shows at a request" do
    def run(query, schema: TestApp::Schema, **)
      config = GraphQL::Transport::WebSocket::Config.new(schema: schema, allowed_origins: [], **)
      context = GraphQL::Transport::Execution.connect(config, nil, nil)
      GraphQL::Transport::Execution.run(config, { "query" => query }, context: context,
                                                                      allowed: config.allowed_operations)
    end

    it "names on_connect when it returns something else than a Hash" do
      expect { run("{ ping }", on_connect: ->(*) { true }) }
        .to raise_error(GraphQL::Error, /on_connect must return a Hash.*, got TrueClass/)
    end

    it "answers a subscription to a schema that has none with graphql-ruby's error" do
      schema = Class.new(GraphQL::Schema) { query TestApp::QueryType }
      expect(run("subscription { greeted { greeting } }", schema: schema)["errors"].first["message"])
        .to eq("Schema is not configured for subscriptions")
    end

    it "names the plugin that a schema with subscriptions lacks" do
      schema = Class.new(GraphQL::Schema) do
        query TestApp::QueryType
        subscription TestApp::SubscriptionType
      end
      expect { run("subscription { greeted { greeting } }", schema: schema) }
        .to raise_error(GraphQL::Error, /needs `use GraphQL::Transport::Subscriptions`/)
      expect(run("query subscription { ping }", schema: schema)).to eq({ "data" => { "ping" => "pong" } })
    end
  end
end

# frozen_string_literal: true

# Runs outside a reactor on purpose: this endpoint must work in any Rack server.
RSpec.describe GraphQL::Transport::HTTP::App do
  response_type = "application/graphql-response+json"

  def app(**options)
    described_class.new(schema: TestApp::Schema, allowed_origins: ["https://app.example"],
                        on_connect: ->(_payload, _request) { { user: "alice" } }, **options)
  end

  def post(payload, headers = {}, **)
    input = payload.is_a?(String) ? payload : JSON.generate(payload)
    app(**).call(Rack::MockRequest.env_for("/", { method: "POST", input: input,
                                                  "CONTENT_TYPE" => "application/json", **headers }))
  end

  def get(params, headers = {}, **)
    app(**).call(Rack::MockRequest.env_for("/?#{Rack::Utils.build_query(params)}", headers))
  end

  def json(response) = JSON.parse(response.last.join)

  it "leaves the body readable for middleware that reports an error of the schema" do
    env = Rack::MockRequest.env_for("/", method: "POST", input: JSON.generate({ query: "{ boom }" }),
                                         "CONTENT_TYPE" => "application/json")
    expect { app.call(env) }.to raise_error(/boom/)
    expect(env["rack.input"].read).to eq('{"query":"{ boom }"}')
  end

  it "answers a query and a mutation with the context on_connect returned" do
    status, headers, = response = post({ query: "{ viewer }" })
    expect([status, headers["content-type"], json(response)])
      .to eq([200, "application/json; charset=utf-8", { "data" => { "viewer" => "alice" } }])
    mutation = post({ query: "mutation($t: String!) { echo(text: $t) }", variables: { t: "é" } })
    expect(json(mutation)).to eq({ "data" => { "echo" => "é" } })
  end

  it "runs a query from a GET and refuses a mutation" do
    expect(json(get({ query: "query Q($s: Float!) { slow(seconds: $s) }", variables: '{"s":0}', operationName: "Q" })))
      .to eq({ "data" => { "slow" => "slept" } })
    status, headers, = response = get({ query: 'mutation { echo(text: "a") }' })
    expect([status, headers["allow"]]).to eq([405, "POST"])
    expect(json(response)).not_to have_key("data")
  end

  it "picks the media type from Accept" do
    {
      nil => "application/json", "*/*" => "application/json", "application/*" => "application/json",
      response_type => response_type, "#{response_type}, application/json" => response_type,
      "#{response_type};q=0.9, application/json" => "application/json",
      "application/json;q=0.9, #{response_type}" => response_type, "#{response_type};q=0, */*" => "application/json"
    }.each do |accept, expected|
      _, headers, = post({ query: "{ ping }" }, accept ? { "HTTP_ACCEPT" => accept } : {})
      expect(headers["content-type"]).to eq("#{expected}; charset=utf-8"), "Accept: #{accept.inspect}"
    end
    expect(post({ query: "{ ping }" }, { "HTTP_ACCEPT" => "text/html" }).first).to eq(406)
  end

  it "uses status 400 for an operation that did not run only in graphql-response+json" do
    accept = { "HTTP_ACCEPT" => response_type }
    ["{ nope }", "{ bad", "subscription { postUpdated(id: 1) { post { id } } }"].each do |query|
      expect([post({ query: query }).first, post({ query: query }, accept).first]).to eq([200, 400]), query
      expect(json(post({ query: query }))).to match("errors" => [a_hash_including("message" => String)])
    end
    expect(json(post({ query: "query Q { subscription: ping }" }))).to eq({ "data" => { "subscription" => "pong" } })
  end

  it "refuses what is not a GraphQL request, is too large or is not permitted" do
    expect(["", "[]", "{", "{}", '{"query":1}', '{"query":"{ ping }","extensions":1}', "\xFF"].map do |b|
      post(b).first
    end)
      .to all(eq(400))
    expect(get({ query: "{ ping }", variables: "{" }).first).to eq(400)
    expect(post({ query: "{ ping }" }, max_message_bytes: 10).first).to eq(413)
    expect(post({ query: "{ ping }" }, { "CONTENT_TYPE" => "text/plain" }).first).to eq(415)
    expect(post({ query: "{ ping }" }, { "HTTP_ORIGIN" => "https://evil.example" }).first).to eq(403)
    expect(post({ query: "{ ping }" }, on_connect: ->(*) { false }).first).to eq(403)
    expect(app.call(Rack::MockRequest.env_for("/", method: "PUT")).first).to eq(405)
  end

  it "answers a body that the client cut off with 400" do
    [EOFError, Errno::ECONNRESET, Protocol::HTTP::RemoteError].each do |error|
      input = StringIO.new
      input.define_singleton_method(:read) { |*| raise error }
      env = Rack::MockRequest.env_for("/", method: "POST", "CONTENT_TYPE" => "application/json")
      expect(app.call(env.merge("rack.input" => input)).first).to eq(400)
    end
  end

  it "does not take subscriptions" do
    expect { app(allowed_operations: %i[query subscription]) }.to raise_error(ArgumentError, /WebSocket or SSE/)
  end
end

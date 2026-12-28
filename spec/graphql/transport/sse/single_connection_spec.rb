# frozen_string_literal: true

RSpec.describe GraphQL::Transport::SSE::SingleConnection, :async do
  let(:schema) do
    Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      subscription TestApp::SubscriptionType
      use GraphQL::Transport::Subscriptions
    end
  end
  let(:options) { {} }
  let(:on_connect) { ->(_payload, _request) { { user: "alice" } } }
  let(:app) do
    GraphQL::Transport::SSE::App.new(schema: schema, allowed_origins: ["https://app.example"], single_connection: true,
                                     on_connect: on_connect, **options)
  end
  let(:token) { request("PUT").last.first }
  let(:subscription) { 'subscription { postUpdated(id: "1") { post { title } } }' }

  def request(method, path = "/graphql", **headers)
    app.call(Rack::MockRequest.env_for(path,
                                       { method: method,
                                         input: headers.delete(:input) }.compact.merge(headers.transform_keys(&:to_s))))
  end

  def operate(id, query, token: self.token)
    env = { method: "POST", input: JSON.generate({ query: query, extensions: { operationId: id } }),
            "CONTENT_TYPE" => "application/json", "HTTP_X_GRAPHQL_EVENT_STREAM_TOKEN" => token }
    app.call(Rack::MockRequest.env_for("/graphql", env))
  end

  def open = @body = request("GET", "/graphql?token=#{token}").last
  def stop(id) = request("DELETE", "/graphql?operationId=#{id}", HTTP_X_GRAPHQL_EVENT_STREAM_TOKEN: token).first
  def trigger(title) = schema.subscriptions.trigger(:post_updated, { id: "1" }, { "id" => "1", "title" => title })
  def topics = schema.subscriptions.topic_count
  def next_event(id, data) = "event: next\ndata: #{JSON.generate({ id: id, payload: { data: data } })}\n\n"
  def complete(id) = "event: complete\ndata: #{JSON.generate({ id: id })}\n\n"
  def updated(id, title) = next_event(id, { postUpdated: { post: { title: title } } })

  after { (@body || open).close }

  it "does not keep the reactor running once its streams have ended", async: false do
    process = Thread.new { Sync { open.close } }
    expect(process.join(10)).to be(process)
  end

  it "carries the events of every operation, also those from before the stream opened" do
    expect(operate("q", "{ viewer }").first).to eq(202)
    body = open
    operate("s", subscription)
    trigger("final")
    expect(Array.new(5) { body.read })
      .to eq([next_event("q", { viewer: "alice" }), complete("q"), ":\n\n", updated("s", "final"), complete("s")])
    expect(topics).to eq(0)
    expect(operate("s", "{ viewer }").first).to eq(202)
  end

  it "carries the first result of a subscription that returns one, and an empty one of a query" do
    body = open
    operate("s", "subscription { greeted { greeting } }")
    operate("q", "{ viewer @skip(if: true) }")
    expect(Array.new(4) { body.read })
      .to eq([":\n\n", next_event("s", { greeted: { greeting: "hello" } }), next_event("q", {}), complete("q")])
  end

  it "answers a reservation with a token of 256 random bits, which opens the stream" do
    status, _, body = request("PUT")
    expect([status, body]).to match([201, [/\A[\w-]{43}\z/]])
    status, headers, @body = request("GET", "/graphql?token=#{body.first}")
    expect([status, headers["content-type"]]).to eq([200, "text/event-stream; charset=utf-8"])
  end

  it "ends an operation silently when the client stops it" do
    body = open
    operate("s", subscription)
    expect(stop("s")).to eq(200)
    expect([stop("s"), topics]).to eq([200, 0])
    expect(operate("s", "{ viewer }").first).to eq(202)
    expect(Array.new(3) { body.read }).to eq([":\n\n", next_event("s", { viewer: "alice" }), complete("s")])
  end

  it "drops the result of an operation that is stopped while it runs, without touching a new one with its id" do
    body = open
    slow = Async { operate("a", "{ slow(seconds: 0.1) }") }
    stop("a")
    operate("a", subscription)
    expect(slow.wait.first).to eq(202)
    trigger("x")
    expect(Array.new(2) { body.read }).to eq([":\n\n", updated("a", "x")])
  end

  it "releases everything when the stream closes" do
    body = open
    %w[a b].each { |id| operate(id, subscription) }
    expect(GraphQL::Transport.stats).to include(connections: 1, operations: 2)
    body.close
    expect(topics).to eq(0)
    expect(GraphQL::Transport.stats).to include(connections: 0)
    expect(operate("c", "{ viewer }").first).to eq(404)
  end

  it "frees the id of an operation that did not run" do
    status, _, body = operate("a", "{ nope }")
    expect([status, body.first]).to match([400, /Field 'nope' doesn't exist/])
    expect(operate("a", "{ viewer }").first).to eq(202)
  end

  it "refuses a second reader, an operation id in use, and a request without one or without a query" do
    status, _, body = request("PUT")
    expect(status).to eq(201)
    token = body.first
    @body = request("GET", "/graphql?token=#{token}").last
    operate("s", subscription, token: token)
    expect([request("GET", "/graphql?token=#{token}"), operate("s", "{ viewer }", token: token),
            operate(nil, "{ viewer }", token: token), operate("", "{ viewer }", token: token),
            operate("q", nil, token: token), request("DELETE", "/graphql?token=#{token}")].map(&:first))
      .to eq([409, 409, 400, 400, 400, 400])
    trigger("still open")
    expect(Array.new(2) { @body.read }).to eq([":\n\n", updated("s", "still open")])
  end

  it "reserves nothing for a client that on_connect refuses" do
    allow(on_connect).to receive(:call).and_return(false, { user: "alice" })
    expect(request("PUT").first).to eq(403)
  end

  it "drops a stream that was not opened in time, without another request" do
    stub_const("#{described_class}::RESERVATION_TIMEOUT", 0.5)
    gone = Thread::Queue.new
    options[:on_disconnect] = ->(context) { gone << context }
    @body = request("GET", "/graphql?token=#{request("PUT").last.first}").last
    operate("s", subscription)
    expect([gone.pop(timeout: 10), gone.size, topics]).to eq([{ user: "alice" }, 0, 0])
    expect(request("GET", "/graphql?token=#{token}").first).to eq(404)
    expect(@body.closed?).to be(false)
  end

  it "limits the operations, and aborts the stream of a slow client" do
    options.merge!(max_operations_per_connection: 1, max_outbox: 2)
    body = open
    operate("a", subscription)
    expect(operate("b", "{ viewer }").first).to eq(429)
    2.times { trigger("x") }
    expect { body.read }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted)
    expect(topics).to eq(0)
  end

  describe "while on_connect of an operation takes long" do
    let(:on_connect) do
      lambda do |_payload, request|
        sleep 0.05 if request.post?
        { user: "alice" }
      end
    end

    it "starts nothing once the stream has closed" do
      body = open
      operation = Async { operate("s", subscription) }
      body.close
      operation.wait
      expect(topics).to eq(0)
    end

    it "lets the client stop the operation, which then does not run" do
      open
      operations = [subscription, "{ slow(seconds: 0) }"].map.with_index do |query, i|
        Async { operate(i.to_s, query) }.tap { expect(stop(i.to_s)).to eq(200) }
      end
      expect { operations.each(&:wait) }.not_to(change { TestApp::QueryType.slow_finished })
      expect(topics).to eq(0)
    end
  end

  it "answers 404 when the stream closed while the body was read" do
    body = open
    input = StringIO.new(JSON.generate({ query: subscription, extensions: { operationId: "s" } }))
    allow(input).to receive(:read).and_wrap_original do |read, *args|
      body.close
      read.call(*args)
    end
    expect(request("POST", "/graphql?token=#{token}", input: input, CONTENT_TYPE: "application/json").first).to eq(404)
    expect(topics).to eq(0)
  end

  it "answers 403 and frees the id when on_connect refuses an operation" do
    open
    allow(on_connect).to receive(:call).and_return(false, { user: "alice" })
    expect(Array.new(2) { operate("a", "{ viewer }").first }).to eq([403, 202])
  end

  it "answers 400 to an operation id that JSON cannot carry" do
    allow(JSON).to receive(:parse).and_wrap_original do |parse, *args|
      parse.call(*args).tap { |payload| payload["extensions"]["operationId"] = "\xED\xB0\x80" }
    end
    expect(operate("a", subscription).first).to eq(400)
  end

  it "ends every operation when the server stops the task that closes the stream" do
    allow(schema.subscriptions).to receive(:delete_subscription).and_wrap_original do |original, id|
      original.call(id)
      sleep 0.05 # as a broker on the network
    end
    open
    operate("1", 'subscription { postUpdated(id: "1") { post { title } } }')
    operate("2", 'subscription { postUpdated(id: "2") { post { title } } }')
    expect(topics).to eq(2)
    closing = Async { @body.close }
    closing.stop
    sleep 0.15
    expect(topics).to eq(0)
  end

  it "ends every operation when the stream is closed outside of the reactor" do
    open
    %w[1 2].each { |id| operate(id, subscription) }
    Thread.new { @body.close }.join
    expect(topics).to eq(0)
  end

  describe "revalidation" do
    let(:revoked) { [] }
    let(:options) { { revalidate_every: 0.05, on_revalidate: ->(context) { !revoked.include?(context[:user]) } } }

    it "aborts the stream when the user of one of its operations is revoked" do
      body = open
      allow(on_connect).to receive(:call).and_return({ user: "bob" })
      operate("s", subscription)
      revoked << "bob"
      sleep 0.06
      trigger("secret")
      expect { 2.times { body.read } }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted)
      expect(topics).to eq(0)
    end

    it "counts from the reservation" do
      operate("s", subscription)
      revoked << "alice"
      sleep 0.06
      expect { open.read }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted)
    end
  end

  it "refuses another origin, and a token that is not a string" do
    expect(request("PUT", HTTP_ORIGIN: "https://evil.example").first).to eq(403)
    expect(request("DELETE", "/graphql?token[]=x").first).to eq(404)
  end
end

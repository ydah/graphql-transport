# frozen_string_literal: true

RSpec.describe GraphQL::Transport::SSE::App, :async do
  let(:handlers) { broker.handlers }
  let(:broker) do
    Class.new(GraphQL::Transport::Broker::Memory) { attr_reader :handlers }.new
  end
  let(:schema) do
    broker = self.broker
    Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      mutation TestApp::MutationType
      subscription TestApp::SubscriptionType
      use GraphQL::Transport::Subscriptions, broker: broker
    end
  end
  let(:subscription) { 'subscription { postUpdated(id: "1") { post { title viewer } } }' }

  def app(**options)
    described_class.new(schema: schema, allowed_origins: ["https://app.example"],
                        on_connect: ->(_payload, _request) { { user: "alice" } }, **options)
  end

  def post(payload, headers = {}, **)
    input = payload.is_a?(String) ? payload : JSON.generate(payload)
    env = { method: "POST", input: input, "CONTENT_TYPE" => "application/json", "HTTP_ACCEPT" => "text/event-stream" }
    app(**).call(Rack::MockRequest.env_for("/graphql", env.merge(headers)))
  end

  def get(params, **)
    url = "/graphql?#{Rack::Utils.build_query(params)}"
    app(**).call(Rack::MockRequest.env_for(url, "HTTP_ACCEPT" => "text/event-stream"))
  end

  def trigger(title) = schema.subscriptions.trigger(:post_updated, { id: "1" }, { "id" => "1", "title" => title })
  def next_event(data) = "event: next\ndata: #{JSON.generate(data)}\n\n"
  def updated(title) = next_event({ data: { postUpdated: { post: { title: title, viewer: "alice" } } } })

  complete = "event: complete\ndata: \n\n"

  it "tells the server to send what it read unless more is waiting" do
    query = post({ query: "{ ping }" }).last
    ready = [query.ready?]
    ready << query.ready? while query.read
    expect(ready).to eq([true, true, true]) # the result, complete, and the end

    body = post({ query: subscription }).last
    expect(body.ready?).to be(false)
    2.times { |i| trigger("t#{i}") }
    sleep 0.01
    expect([body.ready?, body.read && body.ready?, body.read && body.ready?]).to eq([true, true, false])
    body.close
  end

  describe "the multipart subscription protocol" do
    let(:accept) { "multipart/mixed;boundary=graphql;subscriptionSpec=1.0,application/graphql-response+json" }

    def part(data) = "\r\ncontent-type: application/json\r\n\r\n#{JSON.generate(data)}\r\n--graphql"
    def multipart(query, **) = post({ query: query }, { "HTTP_ACCEPT" => accept }, **)

    it "sends each result with the boundary behind it, so that a client need not wait for the next" do
      status, headers, body = multipart(subscription)
      expect([status, headers["content-type"]]).to eq([200, 'multipart/mixed;boundary="graphql";subscriptionSpec=1.0'])
      updates = %w[first second].map do |title|
        { payload: { data: { postUpdated: { post: { title: title, viewer: "alice" } } } } }
      end
      trigger("first")
      expect(body.read).to eq("\r\n--graphql#{part(updates.first)}")
      trigger("second")
      expect(body.read).to eq(part(updates.last))
      body.close
      expect(handlers).to be_empty
    end

    it "ends with the closing boundary" do
      expect(multipart("{ viewer }").last.each.to_a.join)
        .to eq("\r\n--graphql#{part({ payload: { data: { viewer: "alice" } } })}--\r\n")
    end

    it "sends an empty object whenever nothing happened for keepalive seconds" do
      body = multipart(subscription, keepalive: 0.01).last
      expect([body.read, body.read]).to eq(["\r\n--graphql#{part({})}", part({})])
      body.close
    end

    it "is spoken only with clients that name it and not text/event-stream" do
      types = ['multipart/mixed; subscriptionSpec="1.0"', "multipart/mixed;subscriptionSpec=1.0,text/event-stream",
               "multipart/mixed;deferSpec=20220824,application/json", "multipart/mixed"].map do |value|
        status, headers, = post({ query: "{ ping }" }, { "HTTP_ACCEPT" => value })
        [status, headers["content-type"][/\A[^;]+/]]
      end
      expect(types).to eq([[200, "multipart/mixed"], [200, "text/event-stream"], *[[406, "text/plain"]] * 2])
    end
  end

  describe "a query" do
    it "streams the result and then complete" do
      status, headers, body = post({ query: "query Q($s: Float!) { viewer slow(seconds: $s) }", variables: { s: 0 } })
      expect([status, headers["content-type"]]).to eq([200, "text/event-stream; charset=utf-8"])
      expect(body.each.to_a).to eq([next_event({ data: { viewer: "alice", slow: "slept" } }), complete])
    end

    it "reports validation errors in a next event" do
      events = post({ query: "{ nope }" }).last.each.to_a
      expect(events.first).to start_with("event: next\ndata: {\"errors\":[{\"message\":\"Field 'nope' doesn't exist")
      expect(events.last).to eq(complete)
    end

    it "runs from the parameters of a GET, which cannot run a mutation" do
      query = get({ query: "query A { ping } query B($s: Float!) { slow(seconds: $s) }", operationName: "B",
                    variables: '{"s":0}' })
      expect(query.last.each.first).to eq(next_event({ data: { slow: "slept" } }))
      mutation = get({ query: 'mutation { echo(text: "hi") }' })
      expect(mutation.last.each.first)
        .to eq(next_event({ errors: [{ message: "mutation operations are not allowed" }] }))
    end
  end

  describe "a subscription" do
    it "streams updates until unsubscribe ends it" do
      body = post({ query: subscription }).last
      %w[first final late].each { |title| trigger(title) }
      expect(body.each.to_a).to eq([updated("first"), updated("final"), complete])
      expect(handlers).to be_empty
    end

    it "is released when the server closes the body because the client has gone" do
      body = post({ query: subscription }).last
      expect(handlers.size).to eq(1)
      body.close(Errno::EPIPE.new)
      expect(handlers).to be_empty
      expect(body.read).to be_nil
    end

    it "is released when the request is cancelled before the response exists" do
      allow(broker).to receive(:subscribe).and_wrap_original do |original, *args, &handler|
        original.call(*args, &handler)
        sleep 5
      end
      request = Async { post({ query: subscription }) }
      sleep 0.1
      expect(handlers.size).to eq(1)
      request.stop
      request.wait
      expect(handlers).to be_empty
    end

    it "sends a comment whenever nothing happened for keepalive seconds" do
      body = post({ query: subscription }, keepalive: 0.05).last
      expect([body.read, body.read]).to eq([":\n\n"] * 2)
      body.close
    end

    it "sends the comment also when on_revalidate takes longer than keepalive" do
      slow = ->(_context) { sleep 0.1 }
      body = post({ query: subscription }, keepalive: 0.05, revalidate_every: 0.01, on_revalidate: slow).last
      sleep 0.01
      expect(body.read).to eq(":\n\n")
      body.close
    end

    it "does not wait longer than keepalive" do
      body = post({ query: subscription }, keepalive: 0.01).last
      seconds = Async::Clock.measure { 5.times { body.read } }
      expect(seconds).to be < 4
      body.close
    end

    it "asks on_revalidate once per revalidate_every, and not after the end" do
      calls = 0
      options = { on_revalidate: ->(_context) { calls += 1 }, revalidate_every: 0.1 }
      body = post({ query: subscription }, keepalive: 0.25, **options).last
      expect(body.read).to eq(":\n\n")
      expect(calls).to be <= 2
      trigger("final")
      expect(Array.new(2) { body.read }).to eq([updated("final"), complete])
      calls = 0
      sleep 0.11
      expect([body.read, calls]).to eq([nil, 0])
      body.close
    end

    it "does not send what waits on a completed response after access was revoked" do
      body = post({ query: subscription }, revalidate_every: 0.01, on_revalidate: ->(_context) { false }).last
      trigger("final")
      sleep 0.02
      expect { body.read }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted)
    end

    it "is released once on_revalidate returns false, whether or not events arrive" do
      seen = []
      options = { revalidate_every: 0.05, on_revalidate: ->(context) { (seen << context).size < 3 }, keepalive: 0.04 }
      body = post({ query: subscription }, **options).last
      trigger("first")
      expect(body.read).to eq(updated("first"))
      expect { 10.times { expect(body.read).to eq(":\n\n") } }
        .to raise_error(GraphQL::Transport::SSE::Stream::Aborted, /revoked/)
      expect(seen).to eq([{ user: "alice" }] * 3)
      expect(handlers).to be_empty
    end

    it "is released and its response aborted once max_outbox events wait for a slow client" do
      body = post({ query: subscription }, max_outbox: 2).last
      3.times { trigger("x") }
      expect(handlers).to be_empty
      expect { body.read }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted)
    end

    it "stops the server's task instead of failing it, which would log a warning for every client" do
      body = post({ query: subscription }, max_outbox: 0).last
      reading = Async { body.read }
      trigger("x")
      expect(reading.wait).to be_nil
      expect(reading).to be_stopped
    end
  end

  it "releases the subscription when on_revalidate raises" do
    body = post({ query: subscription }, revalidate_every: 0.01, on_revalidate: ->(_context) { raise "database down" })
    expect { body.last.read }.to raise_error("database down")
    expect(handlers).to be_empty
  end

  it "requires on_revalidate with revalidate_every" do
    expect { app(revalidate_every: 60) }.to raise_error(ArgumentError, /on_revalidate/)
  end

  it "names the server it needs when another one runs it, whose threads would soon all be taken" do
    [{}, { single_connection: true }].each do |options|
      request = Thread.new { expect { post({ query: "{ ping }" }, **options) }.to raise_error(GraphQL::Error, /Falcon/) }
      request.join
    end
  end

  describe "refusals" do
    it "answers 403 to an Origin outside allowed_origins and when on_connect returns false" do
      expect(post({ query: "{ ping }" }, { "HTTP_ORIGIN" => "https://evil.example" }).first).to eq(403)
      expect(post({ query: "{ ping }" }, { "HTTP_ORIGIN" => "https://app.example" }).first).to eq(200)
      expect(post({ query: "{ ping }" }, on_connect: ->(_payload, _request) { false }).first).to eq(403)
    end

    it "answers 405, 406 and 415 to requests that are not a GraphQL over SSE request" do
      statuses = [{ method: "PUT" }, { "HTTP_ACCEPT" => "*/*" }, { "CONTENT_TYPE" => "text/plain" }].map do |headers|
        post({ query: "{ ping }" }, headers).first
      end
      expect(statuses).to eq([405, 406, 415])
    end

    it "answers 400 to an invalid request" do
      bodies = ["", "{", "[]", "{}", '{"query":1}', '{"query":"{ ping }","variables":[]}', "{\"query\":\"\xFF\"}"]
      expect(bodies.map { |body| post(body).first }).to eq([400] * bodies.size)
      expect([get({}), get({ query: "{ ping }", variables: "{" })].map(&:first)).to eq([400, 400])
      expect(get({ "a#{"[b]" * 200}" => "1" }).first).to eq(400)
      expect(get({ query: "{ ping }", operationName: "\xFF" }).first).to eq(400)
    end

    it "answers 413 to a body over max_message_bytes" do
      body = JSON.generate({ query: "{ ping }" })
      expect(post(body, max_message_bytes: body.bytesize).first).to eq(200)
      expect(post(body, max_message_bytes: body.bytesize - 1).first).to eq(413)
    end
  end
end

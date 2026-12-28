# frozen_string_literal: true

require "net/http"
require "puma"
require "puma/server"

RSpec.describe "Puma" do
  let(:on_connect) { ->(_payload, _request) { {} } }
  let(:app) { GraphQL::Transport::SSE::App.new(schema: TestApp::Schema, allowed_origins: :any, on_connect: on_connect) }
  let(:log) { StringIO.new }
  let(:server) { Puma::Server.new(app, nil, min_threads: 1, max_threads: 1, log_writer: Puma::LogWriter.new(log, log)) }
  let!(:port) { server.add_tcp_listener("127.0.0.1", 0).addr[1] }

  before { server.run }
  after { server.stop(true) }

  def post(query, &)
    request = Net::HTTP::Post.new("/", "Content-Type" => "application/json", "Accept" => "text/event-stream")
    request.body = JSON.generate(query: query)
    Net::HTTP.start("127.0.0.1", port, read_timeout: 5) { |http| http.request(request, &) }
  end

  def wait_until = Timeout.timeout(5) { sleep 0.01 until yield }

  # Runs the block and returns the threads in which the events of ActiveSupport::Notifications happened.
  def threads_of(pattern, &)
    threads = []
    ActiveSupport::Notifications.subscribed(->(*) { threads << Thread.current }, pattern, &)
    threads.uniq
  end

  it "runs everything of its connections in one thread, although events come from another" do
    subscription = 'subscription { postUpdated(id: "thread") { post { title } } }'
    received = Thread::Queue.new
    threads = threads_of(/\A(connect|deliver)\.graphql_transport\z/) do
      client = Thread.new { post(subscription) { |response| response.read_body { |chunk| received << chunk } } }
      wait_until { GraphQL::Transport.stats[:operations] == 1 }
      TestApp::Schema.subscriptions.trigger(:post_updated, { id: "thread" }, { "id" => "thread", "title" => "x" })
      received.pop(timeout: 5)
      GraphQL::Transport::Reactor.run { GraphQL::Transport::Stats.sessions.each(&:shut_down) }
      client.join
      wait_until { GraphQL::Transport.stats[:connections].zero? }
    end
    expect(threads.map(&:name)).to eq(["graphql-transport"])
  end

  it "serves more subscribers than it has threads, and events come from any thread" do
    subscription = 'subscription { postUpdated(id: "puma") { post { title } } }'
    received = Thread::Queue.new
    clients = Array.new(3) { Thread.new { post(subscription) { |response| response.read_body(received) } } }
    wait_until { GraphQL::Transport.stats[:operations] == 3 }
    expect(post("{ ping }").body).to include("event: complete")

    TestApp::Schema.subscriptions.trigger(:post_updated, { id: "puma" }, { "id" => "puma", "title" => "from here" })
    expect(Array.new(3) { received.pop(timeout: 5) }).to all(include("from here"))

    transport = GraphQL::Transport
    transport::Reactor.run { transport::Connections.close(transport::Stats.sessions, :interrupt) }
    clients.each(&:join)
    wait_until { transport.stats[:connections].zero? }
  end

  context "when on_connect raises" do
    let(:on_connect) { ->(_payload, _request) { raise "no database" } }

    it "gives the error to the server, as in a request of its own" do
      expect(post("{ ping }").code).to eq("500")
      expect(log.string).to include("no database")
    end
  end

  describe "a server that cannot hand over the socket" do
    def call(**env)
      app.call(Rack::MockRequest.env_for("/", method: "POST", input: '{"query":"{ ping }"}', **env,
                                              "CONTENT_TYPE" => "application/json",
                                              "HTTP_ACCEPT" => "text/event-stream"))
    end

    it "gets an error that names what is needed" do
      expect { call }.to raise_error(GraphQL::Error, /needs Falcon or Puma/)
      expect { call("rack.hijack?" => true, "puma.socket" => Object.new) }.to raise_error(/cannot use the TLS of Puma/)
      stub_const("Puma::Const::VERSION", "6.0.2")
      expect { call("rack.hijack?" => true) }.to raise_error(GraphQL::Error, /needs Puma 6.1 or later, got 6.0.2/)
      stub_const("Puma::Const::VERSION", "6.1.0")
      expect { call("rack.hijack?" => true, "puma.socket" => Object.new) }.to raise_error(/cannot use the TLS of Puma/)
    end
  end

  describe "several processes without a broker between them" do
    def call(workers)
      config = double(options: { workers: workers })
      env = Rack::MockRequest.env_for("/", method: "POST", input: '{"query":"{ ping }"}', "rack.hijack?" => true,
                                           "puma.config" => config, "CONTENT_TYPE" => "application/json",
                                           "HTTP_ACCEPT" => "text/event-stream")
      app.call(env).last.close
    end

    it "raises an error in Puma, where clients would miss events" do
      expect { call(2) }.to raise_error(GraphQL::Error, /needs a broker between the 2 workers .*Redis.new/)
      expect { call(1) }.not_to raise_error
      allow(TestApp::Schema.subscriptions).to receive(:broker).and_return(GraphQL::Transport::Broker::Base.new)
      expect { call(2) }.not_to raise_error
    end

    it "warns once under falcon serve, unless the application chose the broker" do
      memory = GraphQL::Transport::Broker::Memory
      alone = memory.new(default: true)
      expect(Console).to receive(:warn).with(alone, /starts a process for every CPU/).once
      memory.new(default: true).subscribe("in a server of one process") { nil }
      stub_const("Async::Container", Module.new)
      memory.new.subscribe("chosen") { nil }
      2.times { |i| alone.subscribe(i.to_s) { nil } }
    end
  end

  it "shuts down the connections that are still open at the end of the process, which does not wait for more" do
    stub_const("GraphQL::Transport::Reactor::STOP_TIMEOUT", 60)
    reader, writer = IO.pipe
    env = Rack::MockRequest.env_for("/", method: "POST", input: '{"query":"subscription { greeted { greeting } }"}',
                                         "CONTENT_TYPE" => "application/json", "HTTP_ACCEPT" => "text/event-stream",
                                         "rack.hijack?" => true)
    pid = fork do
      ActiveSupport::Notifications.subscribe("disconnect.graphql_transport") do |*, payload|
        writer.write(payload[:reason])
      end
      app.call(env)
    end
    writer.close
    expect(reader.wait_readable(20)&.read).to eq("the server is stopping or reloading its code")
  ensure
    Process.kill(:KILL, pid)
    Process.wait(pid)
  end

  it "closes a stream whose client left before the headers" do
    body = instance_double(GraphQL::Transport::SSE::Stream)
    closed = Thread::Queue.new
    allow(body).to receive(:close) { closed << true }
    GraphQL::Transport::Reactor::Handover.new(body).close
    expect(closed.pop(timeout: 5)).to be(true)
  end
end

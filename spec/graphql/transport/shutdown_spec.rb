# frozen_string_literal: true

RSpec.describe GraphQL::Transport::Shutdown do
  subject(:shutdown) { described_class.new }

  let(:told) { [] }

  # Like a request in Falcon, runs to its end although the reactor is stopping.
  def session(name, until_told: true)
    told = self.told
    shutdown = self.shutdown
    session = Object.new
    session.define_singleton_method(:shut_down) { told << name }
    Async do |task|
      task.defer_stop do
        shutdown.add(session)
        sleep 0.01 until !until_told || told.include?(name)
        shutdown.delete(session)
      end
    end
  end

  # Falcon's containers stop a worker by raising Interrupt in the thread of its reactor.
  it "tells every open session when the reactor is interrupted" do
    worker = Thread.new do
      Sync do
        session("closed", until_told: false)
        session("first")
        session("second")
      end
    end
    worker.report_on_exception = false
    sleep 0.3
    worker.raise(Interrupt)
    expect { worker.join(5) }.to raise_error(Interrupt)
    expect(told).to contain_exactly("first", "second")
  end

  let(:reloader) { Class.new(ActiveSupport::Reloader) }

  def stub_rails = stub_const("Rails", Struct.new(:application).new(Struct.new(:reloader).new(reloader)))

  it "tells the open sessions before Rails reloads the code" do
    stub_rails
    Sync do
      open = double
      allow(open).to receive(:shut_down) { told << "open" }
      order = told
      reloader.to_run(prepend: true) { order << "waiting for all requests" }
      shutdown.add(open)
      reloader.reload!
    ensure
      shutdown.delete(open)
    end
    expect(told).to eq(["open", "waiting for all requests"])
  end

  it "does not keep the reactor running once every session has ended" do
    Sync do
      session("a", until_told: false)
      session("b", until_told: false)
    end
    expect(told).to be_empty
  end

  it "tells the sessions of Puma in the thread that serves them, although a request reloads the code" do
    stub_rails
    shutdown
    hide_const("Rails")
    reactor = GraphQL::Transport::Reactor
    told = Thread::Queue.new
    open = double
    allow(open).to receive(:shut_down) { told << reactor.current? }
    reactor.call { shutdown.add(open) }
    reloader.reload!
    expect(told.pop(timeout: 5)).to be(true)
  ensure
    reactor.call { shutdown.delete(open) }
  end

  it "aborts the subscriptions and the reserved streams of Server-Sent Events", :async do
    stub_rails
    app = GraphQL::Transport::SSE::App.new(schema: TestApp::Schema, allowed_origins: :any, single_connection: true)
    hide_const("Rails")
    request = lambda do |method, path = "/"|
      app.call(Rack::MockRequest.env_for(path, method: method, "CONTENT_TYPE" => "application/json",
                                               input: '{"query":"subscription { greeted { greeting } }"}',
                                               "HTTP_ACCEPT" => "text/event-stream")).last
    end
    bodies = [request.call("POST"), request.call("GET", "/?token=#{request.call("PUT").first}")]
    reloader.reload!
    bodies.each do |body|
      expect { 3.times { body.read } }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted, /reloading its code/)
    end
  end

  it "aborts a subscription that calls write_subscription itself, which runs in a fiber of GraphQL::Dataloader" do
    stub_rails
    ticks = Class.new(GraphQL::Schema::Subscription) do
      graphql_name "Ticks"
      field :position, Integer, hash_key: :position
      define_method(:subscribe) do
        write_subscription
        { position: 0 }
      end
    end
    subscriptions = Class.new(GraphQL::Schema::Object) do
      graphql_name "Subscription"
      field :ticks, subscription: ticks
    end
    schema = Class.new(TestApp::Schema) do
      subscription subscriptions
      use GraphQL::Dataloader
    end
    app = GraphQL::Transport::SSE::App.new(schema: schema, allowed_origins: :any)
    hide_const("Rails")
    env = Rack::MockRequest.env_for("/", method: "POST", input: '{"query":"subscription { ticks { position } }"}',
                                         "CONTENT_TYPE" => "application/json", "HTTP_ACCEPT" => "text/event-stream")
    Sync do
      body = app.call(env).last
      expect(body.read).to include('{"position":0}')
      reloader.reload!
      expect { body.read }.to raise_error(GraphQL::Transport::SSE::Stream::Aborted, /reloading its code/)
    ensure
      body&.close
    end
  end
end

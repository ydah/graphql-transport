# frozen_string_literal: true

require "active_support/dependencies"

RSpec.describe GraphQL::Transport::Executor, :async do
  let(:interlock) { ActiveSupport::Dependencies.interlock }
  let(:executor) { Class.new(ActiveSupport::Executor) }
  let(:reloading_enabled) { true }
  let(:on_connect) { ->(_payload, _request) { { user: "alice" } } }
  let(:app) do
    connect = ->(*args) { on_connect.call(*args) }
    GraphQL::Transport::SSE::App.new(schema: TestApp::Schema, allowed_origins: [], on_connect: connect)
  end

  before do
    app
    config = double(reloading_enabled?: reloading_enabled)
    stub_const("Rails", Struct.new(:application).new(Struct.new(:executor, :config).new(executor, config)))
  end

  around do |example|
    level = ActiveSupport::IsolatedExecutionState.isolation_level
    ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
    example.run
  ensure
    ActiveSupport::IsolatedExecutionState.isolation_level = level
  end

  # As the middleware of Rails does it for every request, which has the lock only when the code can be reloaded.
  def request(query)
    env = Rack::MockRequest.env_for("/", method: "POST", input: JSON.generate(query: query),
                                         "HTTP_ACCEPT" => "text/event-stream", "CONTENT_TYPE" => "application/json")
    executor.wrap do
      interlock.start_running if reloading_enabled
      body = app.call(env).last
      yield body
    ensure
      body&.close
      interlock.done_running if reloading_enabled
    end
  end

  # Another thread, which reloads the code and needs the lock that a request holds.
  def reload = Thread.new { interlock.unloading { nil } }

  it "serves the response after the task that made it has ended" do
    request('subscription { postUpdated(id: "rails") { post { title } } }') do |body|
      TestApp::Schema.subscriptions.trigger(:post_updated, { id: "rails" }, { "id" => "rails", "title" => "x" })
      expect(body.read).to include('"title":"x"')
    end
  end

  it "stops the operation when the server stops the request, or a middleware gives up" do
    ended = Thread::Queue.new
    allow(on_connect).to receive(:call) do
      sleep
    ensure
      ended << true
    end
    Async { request("{ ping }") }.stop
    expect(ended.pop(timeout: 5)).to be(true)
    expect { Async::Task.current.with_timeout(0.05) { request("{ ping }") } }.to raise_error(Async::TimeoutError)
    expect(ended.pop(timeout: 5)).to be(true)
  end

  it "lets the code be reloaded while a request waits for its operation, which may need that, and not afterwards" do
    reloaded = nil
    allow(on_connect).to receive(:call) { (reloaded = reload.join(5)) && {} }
    waiting = request("{ ping }") do |body|
      expect(body.read).to include("pong")
      expect(reloaded).not_to be_nil
      reload.tap { |thread| expect(thread.join(0.1)).to be_nil }
    end
    expect(waiting.join(5)).to be(waiting)
  end

  context "without reloading" do
    let(:reloading_enabled) { false }

    it "leaves the lock alone" do
      thread = request("{ ping }") { reload }
      expect(thread.join(5)).to be(thread)
    end
  end
end

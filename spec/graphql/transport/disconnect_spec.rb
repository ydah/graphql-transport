# frozen_string_literal: true

RSpec.describe "on_disconnect", :async do
  include SessionHelpers

  let(:gone) { [] }
  let(:on_disconnect) { ->(context) { gone << context } }

  describe "over a WebSocket" do
    def finish = sessions.each { |socket, task| socket.disconnect && task.wait }

    it "gets once what on_connect returned, whoever ends the connection" do
      acknowledged(user: "client leaves", on_disconnect: on_disconnect)
      subscribe(acknowledged(user: "server closes", on_disconnect: on_disconnect), "1", "{ ping")
      sessions.last.first.send_json(type: "connection_init")
      finish
      expect(gone).to contain_exactly({ user: "client leaves" }, { user: "server closes" })
    end

    it "is not called for a client that was refused or never introduced itself" do
      start(on_disconnect: on_disconnect).send_json(type: "connection_init", payload: { reject: true })
      start(on_disconnect: on_disconnect)
      finish
      expect(gone).to be_empty
    end

    it "is called when the client left while on_connect ran" do
      socket = start(on_disconnect: on_disconnect, on_connect: ->(*) { sleep(0.05) && { user: "alice" } })
      socket.send_json(type: "connection_init")
      finish
      expect(gone).to eq([{ user: "alice" }])
    end

    it "logs nothing when the application does not ask for it" do
      acknowledged
      expect(Console).not_to receive(:error)
      finish
    end

    it "logs an error, and the session still ends" do
      acknowledged(on_disconnect: ->(_context) { raise "failed" })
      expect(Console).to receive(:error).with(anything, an_object_having_attributes(message: "failed"))
      finish
      expect(GraphQL::Transport.stats[:connections]).to eq(0)
    end
  end

  describe "over Server-Sent Events" do
    def app(**)
      GraphQL::Transport::SSE::App.new(schema: TestApp::Schema, allowed_origins: :any, on_disconnect: on_disconnect,
                                       on_connect: ->(*) { { user: "alice" } }, **)
    end

    def env(method, path = "/", **)
      Rack::MockRequest.env_for(path, method: method, "CONTENT_TYPE" => "application/json",
                                      "HTTP_ACCEPT" => "text/event-stream", **)
    end

    it "is called once for a response" do
      body = app.call(env("POST", input: JSON.generate(query: "subscription { greeted { greeting } }"))).last
      expect(gone).to be_empty
      2.times { body.close }
      expect(gone).to eq([{ user: "alice" }])
    end

    it "is called once for a shared stream, and not for its operations" do
      single = app(single_connection: true)
      path = "/?token=#{single.call(env("PUT")).last.first}"
      body = single.call(env("GET", path)).last
      single.call(env("POST", path, input: JSON.generate(query: "{ ping }", extensions: { operationId: "1" })))
      expect(gone).to be_empty
      body.close
      expect(gone).to eq([{ user: "alice" }])
    end

    it "is called when a fiber without a task closes the response, as Rails does" do
      body = app.call(env("POST", input: JSON.generate(query: "{ ping }"))).last
      Fiber.new { body.close }.resume
      expect(gone).to eq([{ user: "alice" }])
    end

    it "is called when the server stops the request although its response exists" do
      # Only in Rails does another task make the response.
      application = double(executor: Class.new(ActiveSupport::Executor), config: double(reloading_enabled?: false))
      allow(GraphQL::Transport::Executor).to receive_messages(application: application, verify!: nil)
      request = nil
      stop = lambda do |*|
        Async::Task.run(Fiber.scheduler) do |task|
          task.yield # until the operation has run
          request.stop
        end
        { user: "alice" }
      end
      app = app(on_connect: stop)
      request = Async do |task|
        task.yield # so that the variable is set
        app.call(env("POST", input: '{"query":"{ ping }"}'))
      end
      request.wait
      sleep 0.01
      expect([request.stopped?, gone]).to eq([true, [{ user: "alice" }]])
    end

    it "is called when the server stops the request that reserves a stream" do
      request = nil
      stop = lambda do |*|
        Async::Task.run(Fiber.scheduler) do |task|
          task.yield # until the stream is reserved, which starts a task
          request.stop
        end
        { user: "alice" }
      end
      app = app(on_connect: stop, single_connection: true)
      request = Async do |task|
        task.yield # so that the variable is set
        app.call(env("PUT"))
      end
      request.wait
      expect([request.stopped?, gone]).to eq([true, [{ user: "alice" }]])
    end

    it "does not hold up who closes the response, or calls it for others" do
      release = Thread::Queue.new
      gone = Thread::Queue.new
      waits = ->(context) { release.pop(timeout: 10) || gone.push(context) }
      bodies = Array.new(3) { app(on_disconnect: waits).call(env("POST", input: '{"query":"{ ping }"}')).last }
      bodies.each(&:close)
      expect(gone).to be_empty
      release.close
      expect(Array.new(3) { gone.pop(timeout: 10) }).to eq([{ user: "alice" }] * 3)
    end

    it "may wait although the server stops the task that closes the response" do
      waits = ->(context) { sleep(0.05) && gone.push(context) }
      body = app(on_disconnect: waits).call(env("POST", input: JSON.generate(query: "{ ping }"))).last
      task = Async { body.close }
      task.stop
      sleep 0.1
      expect(gone).to eq([{ user: "alice" }])
    end
  end
end

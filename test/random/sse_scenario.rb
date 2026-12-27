# frozen_string_literal: true

require "rack/mock"

class SSEScenario < Scenario
  KEEPALIVE = GraphQL::Transport::SSE::Stream::KEEPALIVE
  COMPLETE = GraphQL::Transport::SSE::Stream::COMPLETE
  CONFIG = Struct.new(:reloading_enabled?).new(false)
  EVENT = /\Aevent: (next|complete)\ndata: [^\n]*\n\n\z/

  private

  def start
    # As in Rails, where a task of its own makes the response, or not.
    application = Struct.new(:executor, :config).new(Class.new(ActiveSupport::Executor), CONFIG) if chance(0.5)
    GraphQL::Transport::Executor.define_singleton_method(:application) { application }
    ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
    @single = chance(0.6)
    @app = GraphQL::Transport::SSE::App.new(**options, keepalive: 0.01, single_connection: @single)
    @tokens = []
    @readers = []
    @requests = []
  end

  def step # rubocop:disable Metrics/CyclomaticComplexity
    case @random.rand(12)
    when 0..4 then @single && @tokens.any? ? operate(pick(@tokens)) : stream(pick(QUERIES))
    when 5..6 then @single ? open_stream : stream(pick(QUERIES))
    when 7 then stop_operation(pick(@tokens)) if @tokens.any?
    when 8..10 then trigger
    when 11 then pick(@readers)&.stop
    end
  end

  def request(method, query = "", **)
    env = { method: method, "CONTENT_TYPE" => "application/json", "HTTP_ACCEPT" => "text/event-stream", ** }
    status, _, body = @app.call(Rack::MockRequest.env_for("/graphql#{query}", env))
    [status, body]
  end

  # The server may stop any request.
  def client(&)
    task = @task.async(&)
    @requests << task
    return unless chance(0.2)

    @task.async do
      pause(0.003)
      task.stop
    end
  end

  def stream(query)
    client do
      status, body = request("POST", input: JSON.generate(query: query))
      status == 200 ? read(body) : @problems << "status #{status} for an operation"
    end
  end

  def operate(token)
    input = JSON.generate(query: pick(QUERIES), extensions: { operationId: @random.rand(4).to_s })
    client do
      status, = request("POST", "?token=#{token}", input: input)
      @problems << "status #{status} for an operation" unless [202, 400, 404, 409, 429].include?(status)
    end
  end

  def open_stream
    @requests << @task.async do
      token = request("PUT").last.first
      @tokens << token
      pause(0.004)
      status, body = request("GET", "?token=#{token}")
      next if status == 404 # disconnect_user ended it

      status == 200 ? read(body) : @problems << "status #{status} for a stream"
    end
  end

  def stop_operation(token)
    @requests << @task.async { request("DELETE", "?token=#{token}&operationId=#{@random.rand(4)}") }
  end

  # The task puts itself in the list: whoever started it may be stopped before it could.
  def read(body)
    @task.async do |task|
      @readers << task
      events = []
      while (event = body.read)
        events << event
        pause(0.003) if chance(0.2)
      end
    rescue GraphQL::Transport::SSE::Stream::Aborted
      nil
    ensure
      check(events)
      body.close
    end
  end

  def check(events)
    @problems << "a malformed event" unless events.all? { |event| event == KEEPALIVE || event.match?(EVENT) }
    completed_at = events.index(COMPLETE)
    @problems << "an event after complete" if completed_at && completed_at != events.size - 1
  end

  def finish
    eventually("a request is still running") { @requests.all?(&:finished?) }
    @readers.each(&:stop)
  end
end

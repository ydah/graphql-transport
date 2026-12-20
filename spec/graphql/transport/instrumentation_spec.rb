# frozen_string_literal: true

RSpec.describe GraphQL::Transport::Instrumentation, :async do
  include SessionHelpers

  def capture(&block)
    events = []
    callback = ->(name, _start, _finish, _id, payload) { events << [name, payload] }
    ActiveSupport::Notifications.subscribed(callback, /\.graphql_transport\z/, &block)
    events
  end

  it "publishes connect, operation, deliver and disconnect events" do
    events = capture do
      socket = acknowledged
      subscribe(socket, "1", "subscription { postUpdated(id: \"instrumented\") { post { title } } }",
                operationName: nil)
      settle(socket)
      trigger("instrumented", "hello")
      socket.receive
      socket.disconnect
      sessions.last.last.wait
    end

    expect(events.to_h { |name, payload| [name, payload] }).to include(
      "connect.graphql_transport" => { accepted: true },
      "operation.graphql_transport" => { operation_name: nil, operation_type: "subscription" },
      "deliver.graphql_transport" => { topic: ":postUpdated:id:instrumented", count: 1 },
      "disconnect.graphql_transport" => hash_including(code: nil, duration: a_kind_of(Float))
    )
  end

  it "reports a rejected connection" do
    events = capture do
      socket = start
      socket.send_json(type: "connection_init", payload: { reject: true })
      socket.receive
    end
    expect(events).to include(["connect.graphql_transport", { accepted: false }])
  end
end

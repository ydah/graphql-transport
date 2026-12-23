# frozen_string_literal: true

RSpec.describe GraphQL::Transport::Subscriptions, :async do
  include SessionHelpers

  # Like Redis, registers the handler and then gives up the fiber while the command is written.
  let(:broker) do
    Class.new(GraphQL::Transport::Broker::Memory) do
      attr_reader :handlers

      def subscribe(...) = super.tap { sleep 0.1 }
    end.new
  end

  let(:schema) do
    broker = self.broker
    Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      subscription TestApp::SubscriptionType
      use GraphQL::Transport::Subscriptions, broker: broker
    end
  end

  it "releases a subscription completed while the broker is still subscribing to its topic" do
    socket = acknowledged(schema: schema)
    subscribe_post(socket, "1", "early-complete")
    socket.send_json(id: "1", type: "complete")
    settle(socket)
    expect(socket.silent?).to be(true)
    expect(broker.handlers).to be_empty
  end

  it "releases a subscription whose client disconnects while the broker is still subscribing" do
    socket = acknowledged(schema: schema)
    subscribe_post(socket, "1", "early-disconnect")
    settle(socket)
    socket.disconnect
    sessions.last.last.wait
    sleep 0.2
    expect(broker.handlers).to be_empty
  end
end

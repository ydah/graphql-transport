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

  it "refuses to trigger with an object that would reach subscribers as its to_s" do
    opaque = Class.new { def self.name = "Post" }.new
    [opaque, { post: opaque }, [1, { "a" => [opaque] }], Struct.new(:id).new(1)].each do |object|
      expect { schema.subscriptions.trigger(:post_updated, { id: "1" }, object) }
        .to raise_error(GraphQL::Error, /cannot send .+ to subscribers: it has neither a GlobalID nor a JSON form/)
    end
    fine = { "title" => "#<text>", at: Time.now, list: [nil, 1.5, :symbol] }
    expect { schema.subscriptions.trigger(:post_updated, { id: "1" }, fine) }.not_to raise_error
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

  it "skips subscribers that delivering the same event to others has ended" do
    ended = instance_double(GraphQL::Transport::WebSocket::Session, bind_subscription: nil, unbind_subscription: nil)
    first = instance_double(GraphQL::Transport::WebSocket::Session, bind_subscription: nil)
    ids = [[first, "title"], [ended, "id"]].map do |session, field|
      schema.execute("subscription { postUpdated(id: \"1\") { post { #{field} } } }",
                     context: { transport: { session: session, operation_id: "1" } }).context[:subscription_id]
    end
    allow(first).to receive(:deliver) { schema.subscriptions.delete_subscription(ids.last) }
    allow(Console).to receive(:error)
    schema.subscriptions.trigger(:post_updated, { id: "1" }, { "id" => "1", "title" => "t" })
    expect(first).to have_received(:deliver).once
    expect(Console).not_to have_received(:error)
  end
end

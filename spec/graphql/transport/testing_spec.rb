# frozen_string_literal: true

require "graphql/transport/testing"

RSpec.describe GraphQL::Transport::Testing do
  let(:schema) { TestApp::Schema }
  let(:query) { "subscription($id: ID!) { postUpdated(id: $id) { post { title viewer } } }" }

  def subscribe(id, &) = described_class.subscribe(schema, query, variables: { id: id }, context: { user: "alice" }, &)

  def trigger(id, title)
    schema.subscriptions.trigger(:post_updated, { id: id }, { "id" => id, "title" => title })
  end

  it "collects what each client receives, and unsubscribes after the block" do
    titles = subscribe("1") do |alice|
      subscribe("2") do |bob|
        trigger("1", "a")
        trigger("2", "b")
        trigger("1", "c")
        expect([alice, bob].map(&:completed?)).to eq([false, false])
        [alice, bob].map { |client| client.results.map { |result| result.dig("data", "postUpdated", "post", "title") } }
      end
    end
    expect(titles).to eq([%w[a c], %w[b]])
    expect(schema.subscriptions.topic_count).to eq(0)
  end

  it "has the first result of a subscription that returns one, and knows when the server ended it" do
    described_class.subscribe(schema, "subscription { greeted { greeting } }") do |client|
      expect(client.results).to eq([{ "data" => { "greeted" => { "greeting" => "hello" } } }])
      expect(client).not_to be_completed
    end
    ended = %w[final stop].map do |title|
      subscribe("1") do |client|
        trigger("1", title)
        [client.completed?, client.results.size]
      end
    end
    expect(ended).to eq([[true, 1], [true, 0]])
  end

  it "names what the schema lacks" do
    bare = Class.new(GraphQL::Schema) { query TestApp::Schema.query }
    expect { described_class.subscribe(bare, "{ a }") }
      .to raise_error(ArgumentError, /needs `use GraphQL::Transport::Subscriptions`/)
    bare.use GraphQL::Transport::Subscriptions, broker: GraphQL::Transport::Broker::Redis.new(url: "redis://localhost")
    expect { described_class.subscribe(bare, "{ a }") }
      .to raise_error(ArgumentError, /needs `broker: .*Memory.new` in the test environment, got .*Redis/)
  end

  # The example in the README.
  it "runs a subscription class that returns the object of the trigger" do
    post_type = Class.new(GraphQL::Schema::Object) do
      graphql_name "Post"
      field :title, String
    end
    post_updated = Class.new(GraphQL::Schema::Subscription) do
      graphql_name "PostUpdated"
      argument :id, GraphQL::Types::ID
      field :post, post_type
      define_method(:update) { |**| { post: object } }
    end
    subscription_type = Class.new(GraphQL::Schema::Object) do
      graphql_name "Subscription"
      field :post_updated, subscription: post_updated
    end
    app = Class.new(GraphQL::Schema) do
      query TestApp::Schema.query
      subscription subscription_type
      use GraphQL::Transport::Subscriptions
    end
    query = "subscription($id: ID!) { postUpdated(id: $id) { post { title } } }"
    described_class.subscribe(app, query, variables: { id: 1 }) do |client|
      app.subscriptions.trigger(:post_updated, { id: 1 }, { "title" => "Hello" })
      expect(client.results).to eq([{ "data" => { "postUpdated" => { "post" => { "title" => "Hello" } } } }])
    end
  end

  it "unsubscribes when the block raises" do
    expect { subscribe("1") { raise "failed" } }.to raise_error("failed")
    expect(schema.subscriptions.topic_count).to eq(0)
  end

  it "has the errors of a subscription that did not start" do
    described_class.subscribe(schema, "subscription { nope }") do |client|
      expect(client).to be_completed
      expect(client.results).to match([{ "errors" => [a_hash_including("message" => /nope/)] }])
    end
  end
end

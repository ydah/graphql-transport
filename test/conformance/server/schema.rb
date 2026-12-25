# frozen_string_literal: true

require "graphql/transport"

# This option came with Execution::Next, and the older versions of graphql that the gem supports do not know it.
unless GraphQL::Schema::Field.instance_method(:initialize).parameters.include?(%i[key resolve_legacy_instance_method])
  GraphQL::Schema::Field.prepend(Module.new do
    def initialize(**options, &) = super(**options.except(:resolve_legacy_instance_method), &)
  end)
end

module TestApp
  class PostType < GraphQL::Schema::Object
    field :id, ID, null: false, hash_key: "id", broadcastable: true
    field :title, String, null: false, hash_key: "title", broadcastable: true
    field :viewer, String, null: false, resolve_legacy_instance_method: true

    def viewer = context[:user].to_s
  end

  class PostUpdated < GraphQL::Schema::Subscription
    class << self
      attr_accessor :updates
    end
    self.updates = 0

    argument :id, ID
    field :post, PostType, null: false, hash_key: :post, broadcastable: true

    def update(id:) # rubocop:disable Lint/UnusedMethodArgument
      self.class.updates += 1
      case object["title"]
      when "final" then unsubscribe({ post: object })
      when "stop" then unsubscribe
      end
      { post: object }
    end
  end

  class Forbidden < GraphQL::Schema::Subscription
    field :post, PostType, hash_key: :post

    def subscribe = raise GraphQL::ExecutionError, "not allowed"
  end

  class Greeted < GraphQL::Schema::Subscription
    field :greeting, String, hash_key: :greeting

    def subscribe = { greeting: "hello" }
  end

  class SubscriptionType < GraphQL::Schema::Object
    field :post_updated, subscription: PostUpdated, broadcastable: true
    field :forbidden, subscription: Forbidden
    field :greeted, subscription: Greeted
  end

  class QueryType < GraphQL::Schema::Object
    class << self
      attr_accessor :slow_finished
    end
    self.slow_finished = 0

    field :ping, String, null: false, resolve_legacy_instance_method: true
    field :viewer, String, null: false, resolve_legacy_instance_method: true
    field :server_pid, Integer, null: false, resolve_legacy_instance_method: true
    field :boom, String, resolve_legacy_instance_method: true
    field :block_process, String, null: false, resolve_legacy_instance_method: true do
      argument :seconds, Float
    end
    field :slow, String, null: false, resolve_legacy_instance_method: true do
      argument :seconds, Float
    end

    def ping = "pong"
    def viewer = context[:user].to_s
    def server_pid = Process.pid
    def boom = raise "boom"

    # Stalls the whole reactor, so this process accepts no connections meanwhile.
    def block_process(seconds:)
      Fiber.blocking { sleep seconds }
      "unblocked"
    end

    def slow(seconds:)
      sleep seconds
      self.class.slow_finished += 1
      "slept"
    end
  end

  class MutationType < GraphQL::Schema::Object
    field :echo, String, null: false, resolve_legacy_instance_method: true do
      argument :text, String
    end

    def echo(text:) = text
  end

  # Fields backed by instance methods need resolve_legacy_instance_method under Execution::Next.
  class Schema < GraphQL::Schema
    broker = case ENV.fetch("BROKER_URL", nil)
             when nil then GraphQL::Transport::Broker::Memory.new
             when /\Aredis/ then GraphQL::Transport::Broker::Redis.new(url: ENV.fetch("BROKER_URL"))
             else GraphQL::Transport::Broker::PostgreSQL.new(url: ENV.fetch("BROKER_URL"))
             end

    query QueryType
    mutation MutationType
    subscription SubscriptionType
    use GraphQL::Transport::Subscriptions, broadcast: true, broker: broker
    use GraphQL::Execution::Next, as_default: true if ENV["EXECUTION_NEXT"] == "1"
  end
end

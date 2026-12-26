# frozen_string_literal: true

# What the random scenarios share: a schema whose broker is slow at times, and the checks once every client has gone.
class Scenario
  # Like a broker on the network, it switches fibers while it subscribes and unsubscribes.
  class Broker < GraphQL::Transport::Broker::Memory
    attr_reader :handlers

    def initialize(random)
      super()
      @random = random
      @slow = random.rand < 0.5
    end

    def subscribe(channel, &) = super.tap { pause }
    def unsubscribe(channel) = super.tap { pause }
    def reconnect = @on_reconnect.each(&:call)

    private

    def pause
      sleep(@random.rand * 0.003) if @slow
    end
  end

  class SlowToSubscribe < GraphQL::Schema::Subscription
    field :greeting, String, hash_key: :greeting

    def subscribe
      sleep 0.002
      { greeting: "hello" }
    end
  end

  class SubscriptionType < GraphQL::Schema::Object
    graphql_name "Subscription"
    field :post_updated, subscription: TestApp::PostUpdated, broadcastable: true
    field :greeted, subscription: TestApp::Greeted
    field :forbidden, subscription: TestApp::Forbidden
    field :slow, subscription: SlowToSubscribe
  end

  QUERIES = [
    'subscription { postUpdated(id: "0") { post { title } } }',
    'subscription { postUpdated(id: "1") { post { title } } }',
    "subscription { greeted { greeting } }", "subscription { slow { greeting } }",
    "subscription { forbidden { post { id } } }", "{ slow(seconds: 0.004) }", "{ ping }", "{ nope }"
  ].freeze
  LOADERS = [nil, GraphQL::Dataloader, GraphQL::Dataloader::AsyncDataloader].freeze

  def initialize(seed)
    @random = Random.new(seed)
    @broker = Broker.new(@random)
    @schema = build_schema(pick(LOADERS), chance(0.5), @broker)
    @problems = []
    @events = Hash.new(0)
  end

  # Returns what went wrong.
  def run
    count_events do
      Sync do |task|
        @task = task
        start
        40.times do
          step
          disconnect_user
          @task.async { @broker.reconnect } if chance(0.03)
          pause(0.002) if chance(0.6)
        end
        finish
        check_leftovers
      ensure
        task.children&.each(&:stop)
      end
    end
    @problems.uniq
  end

  private

  def chance(probability) = @random.rand < probability # rubocop:disable Naming/PredicateMethod
  def pick(items) = items.sample(random: @random)
  def pause(max) = sleep(@random.rand * max)

  def build_schema(loader, broadcast, broker)
    Class.new(GraphQL::Schema) do
      query TestApp::QueryType
      mutation TestApp::MutationType
      subscription SubscriptionType
      use loader if loader
      use GraphQL::Transport::Subscriptions, broadcast: broadcast, broker: broker, reconnect_clients: true
    end
  end

  def options
    { schema: @schema, allowed_origins: :any, max_outbox: pick([4, 1000]), max_operations_per_connection: 4,
      revalidate_every: (0.01 if chance(0.3)), on_revalidate: ->(_) { !chance(0.03) },
      connection_key: ->(context) { context[:user] },
      on_connect: lambda { |*|
        pause(0.002)
        { user: @random.rand(3) }
      } }
  end

  def disconnect_user
    @task.async { @schema.subscriptions.disconnect(@random.rand(3)) } if chance(0.1)
  end

  def trigger
    id = @random.rand(2).to_s
    object = { "id" => id, "title" => pick(%w[a b final stop]) }
    @task.async { @schema.subscriptions.trigger(:post_updated, { id: id }, object) }
  end

  def count_events(&)
    # A request that is stopped during on_connect publishes a connect without accepted.
    count = lambda do |name, _start, _finish, _id, payload|
      @events[name] += 1 if name.start_with?("disconnect") || payload[:accepted]
    end
    ActiveSupport::Notifications.subscribed(count, /\A(dis)?connect\.graphql_transport\z/, &)
  end

  def eventually(problem, seconds: 8)
    give_up_at = now + (@problems.any? ? 0 : seconds)
    sleep 0.005 until (done = yield) || now > give_up_at
    @problems << problem unless done
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def check_leftovers
    subscriptions = @schema.subscriptions
    eventually("a topic is left") { subscriptions.topic_count.zero? }
    eventually("a channel is left") { @broker.handlers.empty? }
    eventually("a subscription is left") { subscriptions.instance_variable_get(:@queries).empty? }
    eventually("a key is left") do
      %i[@sessions @keys].all? { |table| subscriptions.connections.instance_variable_get(table).empty? }
    end
    eventually("a connection is left in the stats") { GraphQL::Transport.stats[:connections].zero? }
    eventually("connect and disconnect differ") do
      @events["connect.graphql_transport"] == @events["disconnect.graphql_transport"]
    end
  end
end

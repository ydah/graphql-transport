# frozen_string_literal: true

require "securerandom"

RSpec.describe GraphQL::Transport::Broker::PostgreSQL, :async do
  let(:url) { ENV.fetch("POSTGRES_URL", "postgresql:///graphql_transport_test") }
  let(:application_name) { "graphql-transport-spec-#{SecureRandom.hex(4)}" }
  let(:subscriber) { described_class.new(url: url, application_name: application_name) }
  let(:publisher) { described_class.new(url: url, application_name: "#{application_name}-publisher") }
  let(:admin) { PG.connect(url) }
  let(:channel) { "graphql-transport:spec:#{SecureRandom.hex(4)}" }
  let(:received) { Thread::Queue.new }

  after { [subscriber, publisher, admin].each(&:close) }

  # The backends of this spec's subscriber that have finished LISTEN.
  def listeners(name = application_name)
    admin.exec_params("SELECT pid FROM pg_stat_activity WHERE application_name = $1 AND query LIKE 'LISTEN%' " \
                      "AND state = 'idle'", [name]).column_values(0)
  end

  def connections(name = application_name)
    admin.exec_params("SELECT COUNT(*) FROM pg_stat_activity WHERE application_name = $1", [name]).getvalue(0, 0).to_i
  end

  def wait_until(timeout: 15)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      raise "condition not met within #{timeout}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
  end

  def listen(channel_name = channel)
    subscriber.subscribe(channel_name) { |payload| received << payload }
    wait_until { listeners.any? }
  end

  it "delivers a payload published by another instance to the handler of its channel" do
    listen("#{channel}: ü:1")
    subscriber.subscribe("#{channel}: ü") { |payload| received << "other:#{payload}" }
    publisher.publish("#{channel}: ü:1", "héllo: 1")
    publisher.publish("nobody", "ignored")
    admin.exec("NOTIFY graphql_transport, 'not ours'")
    admin.exec("NOTIFY graphql_transport")
    publisher.publish("#{channel}: ü", "too")
    expect([received.pop(timeout: 2), received.pop(timeout: 2)]).to eq(["héllo: 1", "other:too"])
    expect(received.pop(timeout: 0.2)).to be_nil
  end

  it "delivers what is published as soon as the first #subscribe has returned" do
    publisher.publish("nobody", "connects")
    subscriber.subscribe(channel) { |payload| received << payload }
    publisher.publish(channel, "at once")
    expect(received.pop(timeout: 2)).to eq("at once")
  end

  it "stops delivering after unsubscribe" do
    listen
    subscriber.unsubscribe(channel)
    publisher.publish(channel, "late")
    expect(received.pop(timeout: 0.3)).to be_nil
  end

  it "reconnects after the connection drops" do
    listen
    terminated = listeners
    terminated.each { |pid| admin.exec_params("SELECT pg_terminate_backend($1)", [pid]) }
    wait_until { (listeners - terminated).any? }
    publisher.publish(channel, "after reconnect")
    expect(received.pop(timeout: 2)).to eq("after reconnect")
  end

  describe "when the server stops answering" do
    let(:proxy) { SilentProxy.new(URI(url).host || "localhost", URI(url).port || 5432) }
    let(:through_proxy) { { url: url, host: "127.0.0.1", port: proxy.port, application_name: application_name } }

    before do
      stub_const("GraphQL::Transport::Broker::Remote::HEARTBEAT", 0.2)
      stub_const("GraphQL::Transport::Broker::Remote::TIMEOUT", 2)
    end

    after { proxy.close }

    it "keeps an idle connection that answers, and replaces one that does not" do
      broker = described_class.new(**through_proxy)
      broker.subscribe(channel) { |payload| received << payload }
      wait_until { listeners.any? }
      connected = listeners
      sleep 0.7
      publisher.publish(channel, "after a while")
      expect(received.pop(timeout: 2)).to eq("after a while")
      expect(listeners).to eq(connected)

      proxy.silence
      wait_until { (listeners - connected).any? }
      publisher.publish(channel, "after reconnect")
      expect(received.pop(timeout: 2)).to eq("after reconnect")
    ensure
      broker&.close
    end

    it "raises when it cannot publish, and publishes the next event" do
      listen
      broker = described_class.new(**through_proxy, application_name: "#{application_name}-proxy")
      broker.publish(channel, "before")
      proxy.silence
      expect { Async::Task.current.with_timeout(5) { broker.publish(channel, "lost") } }
        .to raise_error(PG::ConnectionBad, /no answer/)
      broker.publish(channel, "after")
      expect([received.pop(timeout: 2), received.pop(timeout: 2)]).to eq(%w[before after])
    ensure
      broker&.close
    end
  end

  it "publishes again after the publisher's connection dropped" do
    listen
    publisher.publish(channel, "before")
    admin.exec_params("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = $1",
                      ["#{application_name}-publisher"])
    sleep 0.1
    expect { publisher.publish(channel, "lost") }.to raise_error(PG::Error)
    publisher.publish(channel, "after")
    expect([received.pop(timeout: 2), received.pop(timeout: 2)]).to eq(%w[before after])
  end

  it "notices before it publishes that the server closed the idle connection" do
    stub_const("GraphQL::Transport::Broker::Remote::IDLE", 0)
    listen
    publisher.publish(channel, "before")
    admin.exec_params("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = $1",
                      ["#{application_name}-publisher"])
    sleep 0.1
    publisher.publish(channel, "after")
    expect([received.pop(timeout: 2), received.pop(timeout: 2)]).to eq(%w[before after])
    expect(received.pop(timeout: 0.2)).to be_nil
  end

  it "does not share the publisher's connection with a forked process" do
    publisher.publish(channel, "parent")
    broker = publisher
    topic = channel
    Process.wait(fork { Sync { broker.publish(topic, "child") } })
    expect(Process.last_status).to be_success
    expect { publisher.publish(channel, "parent again") }.not_to raise_error
  end

  it "publishes from a fiber that cannot wait for the one that is publishing, on a connection that it closes" do
    listen
    first = Async { publisher.publish(channel, "from a task") }
    Fiber.new(blocking: true) { publisher.publish(channel, "from a blocking fiber") }.resume
    first.wait
    expect(Array.new(2) { received.pop(timeout: 2) }).to contain_exactly("from a task", "from a blocking fiber")
    wait_until { connections("#{application_name}-publisher") == 1 }
  end

  it "closes its connections" do
    listen
    subscriber.publish(channel, "x")
    expect(connections).to eq(2)
    subscriber.close
    wait_until { connections.zero? }
  end

  it "gives up connecting to a server that does not answer, after a time that the URL can set" do
    stub_const("GraphQL::Transport::Broker::Remote::TIMEOUT", 2)
    silent = TCPServer.new("127.0.0.1", 0)
    address = "postgresql://127.0.0.1:#{silent.addr[1]}/x"
    own_time, default = ["#{address}?connect_timeout=60", address].map do |url|
      Async { described_class.new(url: url).publish(channel, "x") }
    end
    expect { Async::Task.current.with_timeout(20) { default.wait } }.to raise_error(PG::ConnectionBad, /timeout/)
    expect(own_time).to be_running
  ensure
    own_time&.stop
    silent&.close
  end

  it "accepts the largest event NOTIFY takes and refuses a larger one" do
    listen
    largest = "x" * (described_class::MAX_BYTES - channel.bytesize - "#{channel.bytesize}:".bytesize)
    publisher.publish(channel, largest)
    expect(received.pop(timeout: 2)).to eq(largest)
    expect { publisher.publish(channel, "#{largest}x") }.to raise_error(described_class::PayloadTooLarge, /8000 bytes/)
  end
end

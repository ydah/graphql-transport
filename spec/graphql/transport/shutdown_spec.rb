# frozen_string_literal: true

RSpec.describe GraphQL::Transport::Shutdown do
  subject(:shutdown) { described_class.new }

  let(:told) { [] }

  # Like a request in Falcon, runs to its end although the reactor is stopping.
  def session(name, until_told: true)
    told = self.told
    shutdown = self.shutdown
    session = Object.new
    session.define_singleton_method(:shut_down) { told << name }
    Async do |task|
      task.defer_stop do
        shutdown.add(session)
        sleep 0.01 until !until_told || told.include?(name)
        shutdown.delete(session)
      end
    end
  end

  # Falcon's containers stop a worker by raising Interrupt in the thread of its reactor.
  it "tells every open session when the reactor is interrupted" do
    worker = Thread.new do
      Sync do
        session("closed", until_told: false)
        session("first")
        session("second")
      end
    end
    worker.report_on_exception = false
    sleep 0.3
    worker.raise(Interrupt)
    expect { worker.join(5) }.to raise_error(Interrupt)
    expect(told).to contain_exactly("first", "second")
  end

  it "tells the open sessions before Rails reloads the code" do
    reloader = Class.new(ActiveSupport::Reloader)
    stub_const("Rails", Struct.new(:application).new(Struct.new(:reloader).new(reloader)))
    Sync do
      open = double
      allow(open).to receive(:shut_down) { told << "open" }
      order = told
      reloader.to_run(prepend: true) { order << "waiting for all requests" }
      shutdown.add(open)
      reloader.reload!
    ensure
      shutdown.delete(open)
    end
    expect(told).to eq(["open", "waiting for all requests"])
  end

  it "does not keep the reactor running once every session has ended" do
    Sync do
      session("a", until_told: false)
      session("b", until_told: false)
    end
    expect(told).to be_empty
  end
end

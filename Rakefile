# frozen_string_literal: true

require "bundler/gem_tasks"
require "rspec/core/rake_task"

RSpec::Core::RakeTask.new(:spec)

require "rubocop/rake_task"

RuboCop::RakeTask.new

task default: %i[spec rubocop]

require "fileutils"
require "socket"

def with_falcon(env:, count:, log:)
  port = Addrinfo.tcp("127.0.0.1", 0).bind { |socket| socket.local_address.ip_port }
  FileUtils.mkdir_p(File.dirname(log))
  pid = Process.spawn(env, "bundle", "exec", "falcon", "serve", "--bind", "http://127.0.0.1:#{port}",
                      "--count", count.to_s, "--config", "test/conformance/server/config.ru", %i[out err] => log)
  wait_for_port(port)
  yield "ws://127.0.0.1:#{port}/graphql", pid
ensure
  if pid
    Process.kill(:TERM, pid)
    Process.wait(pid)
  end
end

def wait_for_port(port, timeout: 30)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  begin
    TCPSocket.new("127.0.0.1", port).close
  rescue SystemCallError
    if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      raise "Falcon did not listen on #{port} within #{timeout}s"
    end

    sleep 0.2
    retry
  end
end

desc "Run the graphql-ws and graphql-sse conformance tests against Falcon (needs Node, Redis and PostgreSQL)"
task :conformance do
  redis_url = ENV.fetch("REDIS_URL", "redis://localhost:6379")
  postgres_url = ENV.fetch("POSTGRES_URL", "postgresql:///graphql_transport_test")
  [
    ["default execution", {}, 1, "cases"],
    ["Execution::Next", { "EXECUTION_NEXT" => "1" }, 1, "cases"],
    ["Redis broker across 2 processes", { "BROKER_URL" => redis_url }, 2, "multiprocess"],
    ["PostgreSQL broker across 2 processes", { "BROKER_URL" => postgres_url }, 2, "multiprocess"],
    ["server shutdown", {}, 1, "shutdown"]
  ].each_with_index do |(label, env, count, dir), index|
    puts "== conformance: #{label}"
    log = "tmp/conformance-#{index}.log"
    with_falcon(env: env, count: count, log: log) do |url, pid|
      sh(env.merge("GRAPHQL_TRANSPORT_URL" => url, "FALCON_PID" => pid.to_s, "FALCON_LOG" => log),
         "node", "--test", "--test-force-exit", "test/conformance/#{dir}/*.test.mjs")
    end
  end
end

desc "Subscribe, end, trigger and disconnect in random orders, and send damaged uploads (SEEDS=1..100)"
task :random do
  ruby "-W0", "-Ilib", "test/random/run.rb"
end

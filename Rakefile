# frozen_string_literal: true

require "bundler/gem_tasks"
require "rspec/core/rake_task"

RSpec::Core::RakeTask.new(:spec)

require "rubocop/rake_task"

RuboCop::RakeTask.new

task default: %i[spec rubocop]

require "fileutils"
require "socket"

def server_command(server, port, count)
  config = "test/conformance/server/config.ru"
  case server
  when "Falcon"
    ["falcon", "serve", "--bind", "http://127.0.0.1:#{port}", "--count", count.to_s, "--config", config]
  when "Puma" # with fewer threads than the tests open connections
    ["puma", "-b", "tcp://127.0.0.1:#{port}", "-t", "2:2", "-w", (count > 1 ? count : 0).to_s, config]
  end
end

def with_server(server, env:, count:, log:)
  port = Addrinfo.tcp("127.0.0.1", 0).bind { |socket| socket.local_address.ip_port }
  FileUtils.mkdir_p(File.dirname(log))
  pid = Process.spawn(env, "bundle", "exec", *server_command(server, port, count), %i[out err] => log)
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
      raise "The server did not listen on #{port} within #{timeout}s"
    end

    sleep 0.2
    retry
  end
end

desc "Run the graphql-ws and graphql-sse conformance tests (needs Node, Redis and PostgreSQL; SERVERS=Falcon,Puma)"
task :conformance do
  servers = ENV.fetch("SERVERS", "Falcon,Puma").split(",")
  redis_url = ENV.fetch("REDIS_URL", "redis://localhost:6379")
  postgres_url = ENV.fetch("POSTGRES_URL", "postgresql:///graphql_transport_test")
  [
    ["default execution", {}, 1, "cases"],
    ["Execution::Next", { "EXECUTION_NEXT" => "1" }, 1, "cases"],
    ["Redis broker across 2 processes", { "BROKER_URL" => redis_url }, 2, "multiprocess"],
    ["PostgreSQL broker across 2 processes", { "BROKER_URL" => postgres_url }, 2, "multiprocess"],
    ["server shutdown", {}, 1, "shutdown"]
  ].product(servers).each_with_index do |((label, env, count, dir), server), index|
    puts "== conformance: #{label} on #{server}"
    log = "tmp/conformance-#{server}-#{index}.log"
    with_server(server, env: env, count: count, log: log) do |url, pid|
      sh(env.merge("GRAPHQL_TRANSPORT_URL" => url, "SERVER_PID" => pid.to_s, "SERVER_LOG" => log),
         "node", "--test", "--test-force-exit", "test/conformance/#{dir}/*.test.mjs")
    end
  end
end

desc "Subscribe, end, trigger and disconnect in random orders, and send damaged uploads (SEEDS=1..100)"
task :random do
  ruby "-W0", "-Ilib", "test/random/run.rb"
end

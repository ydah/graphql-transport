# frozen_string_literal: true

# Subscribes, ends, triggers and disconnects in random orders, over WebSocket and SSE, and checks that every client gets
# what its protocol allows and that nothing stays in memory. Sends damaged uploads over HTTP too. SEEDS=1..100 chooses
# the scenarios. A seed fixes what happens, but not exactly when, so a failure may take several runs to show again.
require "async"
require "active_support"
require "active_support/notifications"
require "graphql/transport"
require_relative "../conformance/server/schema"
require_relative "scenario"
require_relative "websocket_scenario"
require_relative "sse_scenario"
require_relative "upload_scenario"

Console.logger.level = :fatal
$stdout.sync = true

first, last = ENV.fetch("SEEDS", "1..100").split("..").map { |seed| Integer(seed) }
failures = [WebSocketScenario, SSEScenario, UploadScenario].sum do |scenario|
  failed = (first..(last || first)).count do |seed|
    problems = scenario.new(seed).run
    puts "#{scenario} seed #{seed}: #{problems.join(", ")}" if problems.any?
    problems.any?
  end
  puts "#{scenario}: #{failed} failed"
  failed
end
exit 1 if failures.positive?

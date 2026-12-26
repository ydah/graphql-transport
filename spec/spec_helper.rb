# frozen_string_literal: true

require "active_support"
require "active_support/notifications"
require "graphql/transport"
require_relative "../test/conformance/server/schema"
require_relative "support/fake_socket"
require_relative "support/session_helpers"
require_relative "support/silent_proxy"

# Specs provoke errors and dropped connections on purpose; set CONSOLE_LEVEL=debug to see the logs.
Console.logger.level = :fatal unless ENV.key?("CONSOLE_LEVEL")

RSpec.configure do |config|
  # Enable flags like --only-failures and --next-failure
  config.example_status_persistence_file_path = ".rspec_status"

  # Disable RSpec exposing methods globally on `Module` and `main`
  config.disable_monkey_patching!

  config.expect_with :rspec do |c|
    c.syntax = :expect
  end

  # On a busy machine an update takes longer than the slice, and trigger would return before all are delivered.
  config.before { stub_const("GraphQL::Transport::Subscriptions::TIME_SLICE", Float::INFINITY) }

  config.around(:each, :async) do |example|
    Sync do |task|
      example.run
      # What a failed example did not close would keep the reactor running forever.
      task.reactor.children.each { |child| child.stop unless child.equal?(task) } if example.exception
    end
  end
end

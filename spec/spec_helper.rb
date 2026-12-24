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

  config.around(:each, :async) do |example|
    Sync { example.run }
  end
end

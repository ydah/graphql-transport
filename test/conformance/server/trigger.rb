# frozen_string_literal: true

# Triggers from a process that holds no WebSocket connections, like a background job.
# Usage: BROKER_URL=... ruby trigger.rb <post id> <title>
require "bundler/setup"
require_relative "schema"

id, title = ARGV
TestApp::Schema.subscriptions.trigger(:post_updated, { id: id }, { "id" => id, "title" => title })

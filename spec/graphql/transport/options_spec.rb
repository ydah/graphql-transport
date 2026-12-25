# frozen_string_literal: true

RSpec.describe GraphQL::Transport::Options do
  apps = [GraphQL::Transport::WebSocket::App, GraphQL::Transport::SSE::App, GraphQL::Transport::HTTP::App]

  def build(app, **options) = app.new(schema: TestApp::Schema, allowed_origins: [], **options)

  apps.each do |app|
    it "refuses wrong values when #{app} is built" do
      [
        # As a String, it would allow every origin that is a part of it, such as https://app.example.co.
        { allowed_origins: "https://app.example.com" }, { allowed_origins: nil }, { allowed_origins: [nil] },
        { allowed_origins: ["*"] }, { allowed_origins: ["https://app.example.com/"] },
        { allowed_origins: ["app.example.com"] }, { allowed_origins: ["https://App.example.com"] },
        { allowed_origins: ["https://a.example.com,https://b.example.com"] },
        { allowed_operations: ["query"] }, { allowed_operations: :query }, { allowed_operations: %i[queries] },
        { schema: "TestApp::Schema" }, { on_connect: {} }, { max_message_bytes: "65536" }, { max_message_bytes: -1 }
      ].each do |options|
        expect { build(app, **options) }
          .to raise_error(ArgumentError,
                          /\A#{options.keys.first} must be .*, got #{Regexp.escape(options.values.first.inspect)}\z/)
      end
    end

    it "takes any origin that a browser may send to #{app}" do
      origins = ["https://app.example.com", "http://localhost:3000", "http://[::1]:3000", "chrome-extension://abc",
                 "null"]
      [origins, origins.to_set, [], :any].each do |allowed_origins|
        expect(build(app, allowed_origins: allowed_origins)).to respond_to(:call)
      end
    end
  end

  it "refuses numbers that are texts, as from an environment variable, and lets those be nil that may be" do
    names = %i[connection_init_timeout keepalive pong_timeout max_operations_per_connection max_outbox]
    names.product(["25", nil]) do |name, value|
      message = "#{name} must be a number, got #{value.inspect}"
      expect { build(apps[0], name => value) }.to raise_error(ArgumentError, message)
    end
    { revalidate_every: 0, max_upload_bytes: 2, max_batch_size: 2 }.each do |name, app|
      message = "#{name} must be a number or nil, got \"5\""
      expect { build(apps[app], name => "5") }.to raise_error(ArgumentError, message)
    end
    options = { revalidate_every: 5, on_revalidate: true }
    expect { build(apps[1], **options) }.to raise_error(ArgumentError, "on_revalidate must be callable, got true")
    expect(build(apps[0], keepalive: 0, pong_timeout: 0.5, revalidate_every: nil)).to respond_to(:call)
  end
end

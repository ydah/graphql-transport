# frozen_string_literal: true

# Runs Sessions over FakeSockets inside the example's reactor (the :async metadata).
module SessionHelpers
  def self.included(group)
    group.let(:sessions) { [] }
    group.after do
      sessions.each do |socket, task|
        socket.disconnect
        task.wait
      end
    end
  end

  def start(**)
    config = GraphQL::Transport::WebSocket::Config.new(
      schema: TestApp::Schema, allowed_origins: :any, connection_init_timeout: 0.5,
      on_connect: ->(payload, _request) { payload&.dig("reject") ? false : { user: payload&.dig("user") } },
      **
    )
    socket = FakeSocket.new
    task = Async { GraphQL::Transport::WebSocket::Session.new(socket, nil, config).run }
    sessions << [socket, task]
    socket
  end

  def acknowledged(user: "alice", **options)
    start(**options).tap do |socket|
      socket.send_json(type: "connection_init", payload: { user: user })
      expect(socket.receive).to eq("type" => "connection_ack")
    end
  end

  def subscribe(socket, id, query, **payload)
    socket.send_json(id: id, type: "subscribe", payload: { query: query, **payload })
  end

  def subscribe_post(socket, id, post_id, fields = "post { id title viewer }")
    subscribe(socket, id, "subscription { postUpdated(id: \"#{post_id}\") { #{fields} } }")
  end

  # Messages on one connection are handled in order, so the pong means everything sent before was read.
  def settle(*sockets)
    sockets.each do |socket|
      socket.send_json(type: "ping")
      expect(socket.receive).to eq("type" => "pong")
    end
  end

  def trigger(post_id, title)
    TestApp::Schema.subscriptions.trigger(:post_updated, { id: post_id }, { "id" => post_id, "title" => title })
  end
end

# frozen_string_literal: true

require "graphql/transport/broker/remote"

# The examples of these limits replace them with shorter ones.
RSpec.describe "The documentation" do
  remote = GraphQL::Transport::Broker::Remote
  {
    "README.md" => {
      "The first clients of a process wait for this connection, for up to %d seconds." => remote::FIRST_CONNECTION,
      "as when the server's host disappears, within %d seconds." => remote::HEARTBEAT + remote::TIMEOUT,
      "The process waits up to %d seconds for their answers." => GraphQL::Transport::Reactor::STOP_TIMEOUT
    },
    "docs/design.md" => {
      "%d 秒（`Session::CLOSE_TIMEOUT`）待っても届かなければ" => GraphQL::Transport::WebSocket::Session::CLOSE_TIMEOUT,
      "予約から %d 秒以内にストリームが開かれなければ" => GraphQL::Transport::SSE::SingleConnection::RESERVATION_TIMEOUT
    }
  }.each do |file, sentences|
    it "names the limits that the code has, in #{file}" do
      text = File.read(File.expand_path("../../../#{file}", __dir__), encoding: "UTF-8")
      sentences.each { |sentence, seconds| expect(text).to include(format(sentence, seconds)) }
    end
  end
end

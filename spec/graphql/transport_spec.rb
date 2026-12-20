# frozen_string_literal: true

RSpec.describe GraphQL::Transport do
  it "has a version number" do
    expect(GraphQL::Transport::VERSION).not_to be nil
  end
end

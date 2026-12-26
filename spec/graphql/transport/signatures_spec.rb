# frozen_string_literal: true

require "rbs"

RSpec.describe "sig/graphql/transport.rbs" do
  let(:builder) do
    loader = RBS::EnvironmentLoader.new
    loader.add(path: Pathname(__dir__).join("../../../sig"))
    RBS::DefinitionBuilder.new(env: RBS::Environment.from_loader(loader).resolve_type_names)
  end

  def keywords(name)
    type = RBS::TypeName.parse("::#{name}")
    function = builder.build_instance(type).methods.fetch(:initialize).method_types.first.type
    [function.required_keywords.keys, function.optional_keywords.keys]
  end

  [GraphQL::Transport::WebSocket, GraphQL::Transport::SSE, GraphQL::Transport::HTTP].each do |transport|
    it "has the options of #{transport}::App" do
      required, optional = keywords("#{transport}::App")
      expect(required).to eq(%i[schema allowed_origins])
      expect(required + optional).to match_array(transport::Config.members)
    end
  end

  it "has the options of the subscriptions" do
    own = GraphQL::Transport::Subscriptions.instance_method(:initialize).parameters.filter_map { |k, n| n if k == :key }
    expect(keywords("GraphQL::Transport::Subscriptions").last).to match_array(own)
  end
end

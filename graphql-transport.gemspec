# frozen_string_literal: true

require_relative "lib/graphql/transport/version"

Gem::Specification.new do |spec|
  spec.name = "graphql-transport"
  spec.version = GraphQL::Transport::VERSION
  spec.authors = ["Yudai Takada"]
  spec.email = ["t.yudai92@gmail.com"]

  spec.summary = "graphql-transport-ws server for graphql-ruby subscriptions on Falcon"
  spec.description = <<~DESC.tr("\n", " ").strip
    Serves a graphql-ruby schema over the graphql-transport-ws protocol so the official graphql-ws client
    and Apollo Client can subscribe to it, and over Server-Sent Events. Delivers events across processes
    through a Memory, Redis or PostgreSQL broker.
  DESC
  spec.homepage = "https://github.com/ydah/graphql-transport"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.metadata["allowed_push_host"] = "https://rubygems.org"
  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/master/CHANGELOG.md"

  spec.metadata["rubygems_mfa_required"] = "true"

  # Specify which files should be added to the gem when it is released.
  # The `git ls-files -z` loads the files in the RubyGem that have been added into git.
  gemspec = File.basename(__FILE__)
  spec.files = IO.popen(%w[git ls-files -z], chdir: __dir__, err: IO::NULL) do |ls|
    ls.readlines("\x0", chomp: true).reject do |f|
      (f == gemspec) ||
        f.start_with?(*%w[bin/ Gemfile Rakefile gemfiles/ .gitignore .rspec spec/ test/ docs/],
                      *%w[compose.yml .github/ .rubocop.yml])
    end
  end
  spec.bindir = "exe"
  spec.executables = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ["lib"]

  spec.add_dependency "async", "~> 2.0"
  spec.add_dependency "async-websocket", ">= 0.30"
  spec.add_dependency "graphql", ">= 2.5", "< 3"
  spec.add_dependency "io-stream", ">= 0.6"

  # For more information and examples about making a new gem, check out our
  # guide at: https://guides.rubygems.org/make-your-own-gem/
end

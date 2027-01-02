# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

# Prebuilt sqlite3 binaries embed a fixed ruby_abi_version that mismatches
# Ruby 4.1 preview builds (PATCHLEVEL < 0). Compile from source there only.
gem 'sqlite3', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?

group :test do
  host_sources = ['.ci-dependencies/legionio', '../../LegionIO'].map { |path| File.expand_path(path, __dir__) }
  host_source = host_sources.find { |path| File.directory?(path) && File.file?(File.join(path, 'legionio.gemspec')) }
  if host_source
    gem 'legionio', '>= 1.9.52', path: host_source
    # Existing approved Host test inputs; ordinary released-Host checks use RubyGems.
    %w[
      legion-llm legion-gaia lex-agentic-imagination lex-agentic-language lex-agentic-self lex-agentic-social
      lex-coldstart lex-mind-growth
    ].each do |name|
      sdk = File.expand_path(".ci-dependencies/#{name}", __dir__)
      gem name, path: sdk if File.directory?(sdk) && File.file?(File.join(sdk, "#{name}.gemspec"))
    end
  else
    gem 'legionio', '= 1.9.52'
  end
  scheduler_sources = ['.ci-dependencies/lex-scheduler', '../../extensions-framework/lex-scheduler'].map { |path| File.expand_path(path, __dir__) }
  scheduler_source = scheduler_sources.find { |path| File.directory?(path) && File.file?(File.join(path, 'lex-scheduler.gemspec')) }
  if scheduler_source
    gem 'lex-scheduler', '>= 0.4.8', path: scheduler_source
  else
    gem 'lex-scheduler', '>= 0.4.8'
  end
  gem 'rake'
  gem 'rspec'
  gem 'rspec_junit_formatter'
  gem 'rubocop'
  gem 'rubocop-legion', '~> 0.1'
  gem 'simplecov'
  gem 'webmock'
end

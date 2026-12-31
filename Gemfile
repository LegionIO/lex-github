# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

# Prebuilt sqlite3 binaries embed a fixed ruby_abi_version that mismatches
# Ruby 4.1 preview builds (PATCHLEVEL < 0). Compile from source there only.
gem 'sqlite3', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?

group :test do
  # Native disposable extension-fixture API; runtime requirements stay in the gemspec.
  data_sdk = File.expand_path('.ci-dependencies/legion-data', __dir__)
  if File.directory?(data_sdk)
    gem 'legion-data', '>= 1.11.24', path: data_sdk
  else
    gem 'legion-data', '>= 1.11.24'
  end
  gem 'legionio', '>= 1.9.52'
  gem 'rake'
  gem 'rspec'
  gem 'rspec_junit_formatter'
  gem 'rubocop'
  gem 'rubocop-legion', '~> 0.1'
  gem 'simplecov'
  gem 'webmock'
end

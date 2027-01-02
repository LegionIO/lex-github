# frozen_string_literal: true

# Select the supported local connector before Transport defines its classes.
ENV['LEGION_MODE'] = 'lite'

require 'simplecov'
SimpleCov.start

require 'bundler/setup'
require 'legion/logging'
require 'legion/settings'
require 'legion/cache/helper'
require 'legion/crypt/helper'
require 'legion/data/helper'
require 'legion/json/helper'
require 'legion/transport'

require 'legion/extensions/definitions'
require 'legion/extensions/helpers/lex'
require 'legion/extensions/actors/every'
require 'legion/extensions/actors/once'
require 'legion/extensions/actors/poll'
require 'legion/extensions/actors/subscription'
require 'webmock/rspec'

WebMock.disable_net_connect!(allow: lambda do |uri|
  uri.scheme == 'http' && uri.host == '127.0.0.1' && uri.path == '/callback' && uri.query == 'code=test-code&state=test-state'
end)

require 'legion/extensions/github'

RSpec.configure do |config|
  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.mock_with(:rspec) { |mocks| mocks.verify_partial_doubles = true }
  config.expect_with(:rspec) { |c| c.syntax = :expect }
end

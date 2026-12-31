# frozen_string_literal: true

require 'legion/extensions/github/cli/app'

module Legion
  module Extensions
    module Github
      module Runners
        module App
          include Legion::Extensions::Github::CLI::App

          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :setup, desc: 'Run GitHub App setup on the local daemon', remote_invocable: false, mcp_exposed: false,
                               inputs: { name: { type: :string, required: true }, url: { type: :string, required: true },
                                         webhook_url: { type: :string, required: true }, org: { type: :string }, callback_timeout: { type: :integer } },
                               outputs: { result: { type: :hash } }
            definition :complete_setup, desc: 'Complete local GitHub App setup', remote_invocable: false, mcp_exposed: false,
                                        inputs: { code: { type: :string, required: true } }, outputs: { result: { type: :hash } }
          end

          def self.remote_invocable?
            false
          end

          # Explicitly surface included methods so build_routes picks them up
          # via instance_methods(false).
          def setup(name:, url:, webhook_url:, org: nil, callback_timeout: 300, **)
            super
          end

          def complete_setup(code:, **)
            super
          end

          include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                      Legion::Extensions::Helpers.const_defined?(:Lex, false)
        end
      end
    end
  end
end

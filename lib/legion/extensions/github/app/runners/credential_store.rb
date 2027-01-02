# frozen_string_literal: true

require 'time'
require 'legion/crypt'
require 'legion/extensions/github/helpers/scope_registry'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Github
      module App
        module Runners
          module CredentialStore
            include Legion::Logging::Helper
            include Legion::Extensions::Github::Helpers::ScopeRegistry

            def store_app_credentials(app_id:, private_key:, client_id:, client_secret:, webhook_secret:, **)
              vault_write('app/app_id', value: app_id)
              vault_write('app/private_key', value: private_key)
              vault_write('app/client_id', value: client_id)
              vault_write('app/client_secret', value: client_secret)
              vault_write('app/webhook_secret', value: webhook_secret)
              { result: true }
            end

            def store_oauth_token(user:, access_token:, refresh_token:, expires_in: nil, scope: nil, **)
              data = { 'access_token' => access_token, 'refresh_token' => refresh_token,
                       'expires_in' => expires_in, 'scope' => scope,
                       'stored_at' => Time.now.iso8601 }.compact
              vault_write("oauth/#{user}/token", **data)
              # Also write to canonical delegated path so resolve_vault_delegated can discover the token
              vault_write('oauth/delegated/token', **data)
              { result: true }
            end

            def load_oauth_token(user:, **)
              data = begin
                vault_get("oauth/#{user}/token")
              rescue NotImplementedError, ArgumentError, NameError, TypeError, FrozenError => e
                raise e
              rescue StandardError => e
                handle_exception(e, level: :warn, operation: :github_credential_store_load_oauth_token)
                nil
              end
              { result: data }
            end

            include Legion::Extensions::Helpers::Lex if Legion::Extensions.const_defined?(:Helpers, false) &&
                                                        Legion::Extensions::Helpers.const_defined?(:Lex, false)
          end
        end
      end
    end
  end
end

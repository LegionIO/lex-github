# frozen_string_literal: true

require 'digest'
require 'legion/crypt'
require 'legion/logging/helper'
require 'legion/cache/helper'
require 'legion/crypt/helper'

module Legion
  module Extensions
    module Github
      module Helpers
        module ScopeRegistry
          include Legion::Logging::Helper
          include Legion::Cache::Helper
          include Legion::Crypt::Helper

          def vault_namespace = 'github'

          def credential_fingerprint(auth_type:, identifier:, **)
            Digest::SHA256.hexdigest("#{auth_type}:#{identifier}")[0, 16]
          end

          def scope_status(fingerprint:, owner:, repo: nil, **)
            if repo
              status = scope_cache_get("github:scope:#{fingerprint}:#{owner}/#{repo}")
              return status if status
            end

            scope_cache_get("github:scope:#{fingerprint}:#{owner}") || :unknown
          end

          def register_scope(fingerprint:, owner:, status:, repo: nil, **)
            key = repo ? "github:scope:#{fingerprint}:#{owner}/#{repo}" : "github:scope:#{fingerprint}:#{owner}"
            ttl = if status == :denied
                    scope_denied_ttl
                  else
                    (repo ? scope_repo_ttl : scope_org_ttl)
                  end
            cache_set(key, status, ttl: ttl) if cache_connected?
            local_cache_set(key, status, ttl: ttl) if local_cache_connected?
          end

          def rate_limited?(fingerprint:, **)
            entry = scope_cache_get("github:rate_limit:#{fingerprint}")
            return false unless entry

            entry[:reset_at] > Time.now
          end

          def mark_rate_limited(fingerprint:, reset_at:, **)
            ttl = [(reset_at - Time.now).ceil, 1].max
            value = { reset_at: reset_at, remaining: 0 }
            cache_set("github:rate_limit:#{fingerprint}", value, ttl: ttl) if cache_connected?
            local_cache_set("github:rate_limit:#{fingerprint}", value, ttl: ttl) if local_cache_connected?
          end

          def invalidate_scope(fingerprint:, owner:, repo: nil, **)
            key = repo ? "github:scope:#{fingerprint}:#{owner}/#{repo}" : "github:scope:#{fingerprint}:#{owner}"
            cache_delete(key) if cache_connected?
            local_cache_delete(key) if local_cache_connected?
          end

          def resolve_known_fingerprints
            fingerprints = []

            # Delegated (OAuth user) — check Vault and settings without resolving tokens
            fingerprints << credential_fingerprint(auth_type: :oauth_user, identifier: 'vault_delegated') if vault_delegated_configured?
            fingerprints << credential_fingerprint(auth_type: :oauth_user, identifier: 'settings_delegated') if settings_delegated_configured?

            # App installation — derive from app_id without generating installation tokens
            if (vault_app_id = safe_vault_get('app/app_id'))
              vault_app_id = vault_app_id.fetch(:value) { vault_app_id['value'] } if vault_app_id.is_a?(Hash)
              fingerprints << credential_fingerprint(auth_type: :app_installation, identifier: "vault_app_#{vault_app_id}") if vault_app_id
            end
            if (settings_app_id = safe_settings_dig(:github, :app, :app_id))
              fingerprints << credential_fingerprint(auth_type: :app_installation, identifier: "settings_app_#{settings_app_id}")
            end

            # PAT
            fingerprints << credential_fingerprint(auth_type: :pat, identifier: 'vault_pat') if safe_vault_get('token')
            fingerprints << credential_fingerprint(auth_type: :pat, identifier: 'settings_pat') if safe_settings_dig(:github, :token)

            # CLI and ENV
            fingerprints << credential_fingerprint(auth_type: :cli, identifier: 'gh_cli')
            fingerprints << credential_fingerprint(auth_type: :env, identifier: 'env')

            fingerprints.uniq
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :github_webhooks_resolve_known_fingerprints)
            []
          end

          def vault_delegated_configured?
            safe_vault_get('oauth/delegated/token')
          end

          def settings_delegated_configured?
            defined?(Legion::Settings) && safe_settings_dig(:github, :oauth, :access_token)
          end

          def safe_vault_get(path)
            vault_get(path)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :github_webhooks_safe_vault_get)
            nil
          end

          def safe_settings_dig(*keys)
            Legion::Settings.dig(*keys) if defined?(Legion::Settings)
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :github_webhooks_safe_settings_dig)
            nil
          end

          def scope_cache_get(key)
            if cache_connected?
              result = cache_get(key)
              return result if result
            end
            local_cache_get(key) if local_cache_connected?
          end

          def scope_org_ttl
            return 3600 unless defined?(Legion::Settings)

            Legion::Settings.dig(:github, :scope_registry, :org_ttl) || 3600
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :github_scope_registry_scope_org_ttl)
            3600
          end

          def scope_repo_ttl
            return 300 unless defined?(Legion::Settings)

            Legion::Settings.dig(:github, :scope_registry, :repo_ttl) || 300
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :github_scope_registry_scope_repo_ttl)
            300
          end

          def scope_denied_ttl
            return 300 unless defined?(Legion::Settings)

            Legion::Settings.dig(:github, :scope_registry, :denied_ttl) || 300
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: :github_scope_registry_scope_denied_ttl)
            300
          end
        end
      end
    end
  end
end
